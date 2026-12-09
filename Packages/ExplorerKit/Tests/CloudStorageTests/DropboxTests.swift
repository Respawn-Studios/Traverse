import CryptoKit
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import CloudStorage
import Foundation
import FileOperations
import Testing
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import LocalStorage

#if !DEBUG
// The scripted HTTP tests can use the ordinary consent initializer in Release.
private extension DropboxConsent {
    static func generated(allowingNewItems: Bool = false, rememberingSignIn: Bool = false,
                          access: DropboxAccess = .appFolder, allowingPersonalFolderCreation: Bool = false,
                          personalFileAccess: DropboxPersonalFileAccess = .disabled,
                          allowingPersonalTextUpdates: Bool = false) throws -> (consent: Self, callback: URL) {
        let state = "generated-state"
        let consent = try Self(appKey: "generatedappkey", state: state,
            verifier: String(repeating: "v", count: 43), allowingNewItems: allowingNewItems,
            rememberingSignIn: rememberingSignIn, access: access,
            allowingPersonalFolderCreation: allowingPersonalFolderCreation, personalFileAccess: personalFileAccess,
            allowingPersonalTextUpdates: allowingPersonalTextUpdates)
        var callback = try #require(URLComponents(url: consent.redirectURL, resolvingAgainstBaseURL: false))
        callback.queryItems = [.init(name: "state", value: state), .init(name: "code", value: "generated-code")]
        return (consent, try #require(callback.url))
    }
}
#endif

@Suite struct DropboxTests {
    private static let folder = #"{".tag":"folder","id":"id:reports","name":"Reports","path_lower":"/reports"}"#
    private static let file = #"{".tag":"file","id":"id:note","name":"Note.txt","path_lower":"/note.txt","size":12}"#
    private static let child = #"{".tag":"file","id":"id:child","name":"Child.txt","path_lower":"/reports/child.txt","size":0}"#

    @Test func projectsDropboxFileLockWithoutReleasingWriteHold() throws {
        func item(lock: String) throws -> DropboxEntry {
            let body = """
                {".tag":"file","id":"id:note","name":"Note.txt","path_lower":"/note.txt","size":12,
                "rev":"0123456789abcdef","content_hash":"\(String(repeating: "a", count: 64))","file_lock_info":\(lock)}
                """
            return try #require(DropboxEntry(JSONDecoder().decode(DropboxEntry.Wire.self, from: Data(body.utf8))))
        }
        let detail = try item(lock: #"{"is_lockholder":true,"lockholder_name":"Generated Editor","created":"2026-11-24T10:00:00Z"}"#)
        #expect(detail.fileLock?.heldByYou == true && detail.fileLock?.holder == "Generated Editor" && detail.fileLock?.createdAt != nil)
        #expect(detail.hasSharingOrLock && !detail.hasWritableFileShape)
        let malformed = try item(lock: "false")
        #expect(malformed.fileLock == nil && malformed.hasSharingOrLock && !malformed.hasWritableFileShape)
        let hidden = try item(lock: #"{"is_lockholder":false,"lockholder_name":"Bad\u202Ename","created":"invalid"}"#)
        #expect(hidden.fileLock?.heldByYou == false && hidden.fileLock?.holder == nil && hidden.fileLock?.createdAt == nil)
        let ordinary = try item(lock: "null")
        #expect(ordinary.fileLock == nil && ordinary.hasWritableFileShape)
    }

    @Test func projectsDropboxSharedFolderWithoutReleasingWriteHold() throws {
        func item(sharing: String) throws -> DropboxEntry {
            let body = """
                {".tag":"file","id":"id:note","name":"Note.txt","path_lower":"/note.txt","size":12,
                "rev":"0123456789abcdef","content_hash":"\(String(repeating: "a", count: 64))","sharing_info":\(sharing)}
                """
            return try #require(DropboxEntry(JSONDecoder().decode(DropboxEntry.Wire.self, from: Data(body.utf8))))
        }
        let shared = try item(sharing: #"{"parent_shared_folder_id":"reported","read_only":true}"#)
        #expect(shared.sharedFolder == .readOnly && !shared.hasWritableFileShape)
        let unreportedMode = try item(sharing: #"{"parent_shared_folder_id":"reported"}"#)
        #expect(unreportedMode.sharedFolder == .shared && !unreportedMode.hasWritableFileShape)
        let malformed = try item(sharing: "true")
        #expect(malformed.sharedFolder == nil && malformed.hasSharingOrLock && !malformed.hasWritableFileShape)
        let ordinary = try item(sharing: "null")
        #expect(ordinary.sharedFolder == nil && ordinary.hasWritableFileShape)
    }

    enum ChecksumCase: CaseIterable, Sendable { case matches, differentSize, differentChecksum, changed, chosenCloud, missing }

    @Test(arguments: ChecksumCase.allCases)
    func comparesDropboxContentHashWithoutRequestingFileData(_ mode: ChecksumCase) async throws {
        // SHA-256 of the concatenated binary digests of a full block and "xyz".
        let digest = "d2f5b74978226d7c5e133211eecc4fa077e24e57188c220b00e457c4f074e90b"
        let bytes = Data(repeating: 65, count: 4 << 20) + Data("xyz".utf8)
        let row = """
            {".tag":"file","id":"id:note","name":"Note.txt","path_lower":"/note.txt","size":\(bytes.count),
            "rev":"0123456789abcdef","content_hash":"\(mode == .missing ? "unknown" : digest)"}
            """
        var steps = Self.connecting + [.init(.list, Self.list([row]), argument: ["path": ""])]
        if mode != .chosenCloud && mode != .missing {
            let last = mode == .changed ? row.replacingOccurrences(of: "0123456789abcdef", with: Self.updatedRevision) : row
            steps += [.init(.metadata, Data(row.utf8), argument: ["path": "id:note"]),
                      .init(.metadata, Data(last.utf8), argument: ["path": "id:note"])]
        }
        let transport = Script(steps)
        let session = Self.session(transport)
        let auth = try DropboxConsent.generated()
        let page = try await session.connect(auth.consent, callback: auth.callback)
        let item = try #require(page.items.first)
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let local = fixture.appendingPathComponent("compare.txt")
        let candidate = switch mode {
        case .differentSize: Data("xyz".utf8)
        case .differentChecksum: Data(repeating: 65, count: bytes.count)
        default: bytes
        }
        try candidate.write(to: local)
        #expect(page.canCompareChecksum(item) == (mode != .missing))
        func compare() async throws -> DropboxChecksumComparison {
            try await session.compareChecksum(item, in: page, to: local, excluding: mode == .chosenCloud ? [fixture] : [], retaining: UUID())
        }
        switch mode {
        case .changed: await #expect(throws: DropboxFailure.changed) { try await compare() }
        case .chosenCloud: await #expect(throws: DropboxFailure.localChecksumUnavailable) { try await compare() }
        case .missing: await #expect(throws: DropboxFailure.unsupportedFile) { try await compare() }
        case .matches: #expect(try await compare() == .matches)
        case .differentSize: #expect(try await compare() == .differentSize)
        case .differentChecksum: #expect(try await compare() == .differentChecksum)
        }
        #expect(await transport.count == 0)
        #expect(await transport.writes == 0)
        #expect(try Data(contentsOf: local) == candidate)
    }

    @Test func consentBindsS256AndAUniqueCallbackBeforeExchange() throws {
        let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
        let consent = try DropboxConsent(appKey: "generatedappkey", state: "generated-state", verifier: verifier)
        let authorization = try #require(URLComponents(url: consent.authorizationURL, resolvingAgainstBaseURL: false))
        let fields = Dictionary(uniqueKeysWithValues: try #require(authorization.queryItems).map { ($0.name, $0.value) })
        #expect(authorization.host == "www.dropbox.com" && authorization.path == "/oauth2/authorize")
        #expect(fields["code_challenge"] == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
        #expect(fields["code_challenge_method"] == "S256" && fields["token_access_type"] == "online")
        #expect(fields.keys.contains("client_secret") == false)
        let correct = try #require(URL(string: "db-generatedappkey://2/token?state=generated-state&code=a%2Bb"))
        let request = try consent.tokenRequest(for: correct)
        let encoded = try #require(request.httpBody.flatMap { String(data: $0, encoding: .utf8) })
        #expect(request.url?.absoluteString == "https://api.dropboxapi.com/oauth2/token")
        #expect(encoded.contains("code=a%2Bb") && encoded.contains("code_verifier=" + verifier))
        #expect(!encoded.contains("client_secret") && request.value(forHTTPHeaderField: "Authorization") == nil)
        for invalid in [
            "db-otherappkey://2/token?state=generated-state&code=generated",
            "db-generatedappkey://2/token?state=another-value&code=generated",
            "db-generatedappkey://2/token?state=generated-state&code=one&code=two",
            "db-generatedappkey://2/token?state=generated-state&access_token=generated",
            "db-generatedappkey://2/else?state=generated-state&code=generated",
        ] {
            let url = try #require(URL(string: invalid))
            #expect(throws: DropboxFailure.invalidCallback) { try consent.tokenRequest(for: url) }
        }
    }

    @Test func checksAccountAndBoundsFolderPaginationBeforeOpeningTheExactChild() async throws {
        let transport = Script(Self.connecting + [
            .init(.list, Self.list([Self.folder], cursor: "next", more: true), argument: ["path": ""]),
            .init(.continueList, Self.list([Self.file]), argument: ["cursor": "next"]),
            .init(.metadata, Data(Self.folder.utf8), argument: ["path": "id:reports"]),
            .init(.list, Self.list([Self.child]), argument: ["path": "id:reports"]),
            .init(.metadata, Data(Self.folder.utf8), argument: ["path": "id:reports"]),
        ])
        let session = Self.session(transport)
        let auth = try DropboxConsent.generated()
        let root = try await session.connect(auth.consent, callback: auth.callback)
        #expect(root.folder.isRoot && root.items.map(\.name) == ["Reports", "Note.txt"])
        #expect(!root.isIncomplete && !root.canCreateItems)
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let unusedHistory = DropboxPublicationHistory(stateDirectory: fixture)
        await #expect(throws: DropboxFailure.newItemsUnavailable) {
            try await session.createNewItem(.folder, named: "Unused", in: root, history: unusedHistory)
        }
        let selected = try #require(root.items.first)
        let child = try await session.openFolder(selected, from: root)
        #expect(child.items.map(\.name) == ["Child.txt"])
        #expect(child.path.map(\.name) == ["Dropbox", "Reports"])
        await #expect(throws: DropboxFailure.changed) { try await session.openFolder(selected, from: root) }
        await session.disconnect()
        await #expect(throws: DropboxFailure.changed) { try await session.list(root.folder) }
        #expect(await transport.count == 0)
    }

    @Test func refusesGrantScopeAndAccountSubstitutionBeforeBrowsing() async throws {
        let auth = try DropboxConsent.generated()
        let broad = Script([.init(.token, Self.token(scope: "account_info.read files.metadata.read files.content.read files.content.write"))])
        await #expect(throws: DropboxFailure.incompleteGrant) {
            try await Self.session(broad).connect(auth.consent, callback: auth.callback)
        }
        #expect(await broad.count == 0)
        let other = Script([
            .init(.token, Self.token()),
            .init(.account, Data(#"{"account_id":"dbid:another","disabled":false}"#.utf8)),
        ])
        await #expect(throws: DropboxFailure.incompleteGrant) {
            try await Self.session(other).connect(auth.consent, callback: auth.callback)
        }
        #expect(await other.count == 0)
    }

    @Test func personalDropboxBindsListingAndContentToItsCheckedRootAcrossReconnect() async throws {
        let keychain = GeneratedLoginKeychain()
        let appFolderVault = try DropboxSavedConnection(appKey: "generatedappkey", backend: keychain)
        let personalVault = try DropboxSavedConnection(appKey: "generatedappkey", backend: keychain, access: .personalDropbox)
        let auth = try DropboxConsent.generated(rememberingSignIn: true, access: .personalDropbox)
        let bytes = Data("A checked Dropbox note\n".utf8)
        let file = Self.readableFile(bytes: bytes.count)
        let offline = Data(#"{"access_token":"generated-bearer","token_type":"bearer","expires_in":900,"scope":"account_info.read files.metadata.read files.content.read","refresh_token":"generated-personal-grant","account_id":"dbid:generated"}"#.utf8)
        let opening = Script([.init(.token, offline), .init(.account, Self.personalAccount()),
            .init(.list, Self.list([file]), argument: ["path": ""])] + Self.readText(file, bytes: bytes), personalRoot: "1842")
        let session = Self.session(opening)
        let page = try await session.connect(auth.consent, callback: auth.callback, nickname: "Dropbox Files")
        let item = try #require(page.items.first)
        #expect(page.reconnectIdentity.access == .personalDropbox && !page.canCreateFiles && !page.canCreateItems)
        #expect(try await session.readText(item, in: page).encoded == bytes)
        await #expect(throws: DropboxFailure.savedConnectionUnavailable) { try await session.rememberSignIn(in: appFolderVault) }
        try await session.rememberSignIn(in: personalVault)
        #expect(try await !appFolderVault.hasSavedConnection())
        #expect(try await personalVault.hasSavedConnection())
        await session.disconnect()
        #expect(await opening.count == 0)
        #expect(await opening.writes == 0)
        let cold = Script([.init(.token, Self.token()), .init(.account, Self.personalAccount()),
            .init(.list, Self.list([file]))], personalRoot: "1842")
        let reopened = try await Self.session(cold).connectSaved(from: personalVault, matching: page.reconnectIdentity)
        #expect(reopened.items.map(\.name) == ["Note.txt"] && reopened.reconnectIdentity == page.reconnectIdentity)
        #expect(reopened.connectionNickname == "Dropbox Files" && !reopened.canCreateFiles)
        let movedRoot = Script([.init(.token, Self.token()), .init(.account, Self.personalAccount(namespace: "2288"))], personalRoot: "2288")
        await #expect(throws: DropboxFailure.savedAccountChanged) {
            try await Self.session(movedRoot).connectSaved(from: personalVault, matching: page.reconnectIdentity)
        }
        #expect(await cold.count == 0)
        #expect(await movedRoot.count == 0)
    }

    @Test func personalDropboxRefusesTeamAccountAmbiguousRootAndAnyFallback() async throws {
        #expect(throws: DropboxFailure.invalidConfiguration) {
            try DropboxConsent.generated(allowingNewItems: true, access: .personalDropbox)
        }
        let auth = try DropboxConsent.generated(access: .personalDropbox)
        for proposed in [
            Self.personalAccount(team: #"{"id":"dbtid:generated"}"#),
            Self.personalAccount(home: "2288"),
            Self.personalAccount(namespace: "bad-namespace"),
            Data(#"{"account_id":"dbid:generated","disabled":false}"#.utf8),
        ] {
            let denied = Script([.init(.token, Self.token()), .init(.account, proposed)])
            await #expect(throws: DropboxFailure.personalAccessUnavailable) {
                try await Self.session(denied).connect(auth.consent, callback: auth.callback)
            }
            #expect(await denied.count == 0)
        }
        let refused = Script([.init(.token, Self.token()), .init(.account, Self.personalAccount()),
            .init(.list, Data(), status: 422)], personalRoot: "1842")
        await #expect(throws: DropboxFailure.personalAccessUnavailable) {
            try await Self.session(refused).connect(auth.consent, callback: auth.callback)
        }
        #expect(await refused.count == 0)
    }

    enum PersonalFolderResult: CaseIterable, Sendable { case created, lateConflict, lostReply, changedRoot, missingGrant }

    @Test(arguments: PersonalFolderResult.allCases)
    func personalDropboxCanCreateOnlyAReviewedTopLevelFolder(_ mode: PersonalFolderResult) async throws {
        let directory = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = DropboxPublicationHistory(stateDirectory: directory)
        let auth = try DropboxConsent.generated(rememberingSignIn: true, access: .personalDropbox, allowingPersonalFolderCreation: true)
        #expect(auth.consent.requestedScopes.contains("files.content.write"))
        #expect(!auth.consent.allowsNewItems)
        #expect(throws: DropboxFailure.invalidConfiguration) {
            try DropboxConsent.generated(allowingPersonalFolderCreation: true)
        }
        let writeScope = "account_info.read files.metadata.read files.content.read files.content.write"
        let offline = Data(#"{"access_token":"generated-bearer","token_type":"bearer","expires_in":3600,"scope":"\#(writeScope)","refresh_token":"generated-folder-grant","account_id":"dbid:generated"}"#.utf8)
        if mode == .missingGrant {
            let denied = Script([.init(.token, Self.token())])
            await #expect(throws: DropboxFailure.incompleteGrant) {
                _ = try await Self.session(denied).connect(auth.consent, callback: auth.callback)
            }
            #expect(await denied.count == 0)
            return
        }
        let name = "Created", destination = "/Created"
        let item = #"{".tag":"folder","id":"id:created","name":"Created","path_lower":"/created"}"#
        let rootListing = Script.Step(.list, Self.list([Self.folder]), argument: ["path": ""])
        let occupant = Script.Step(.metadata, Data(item.utf8), argument: ["path": destination])
        let conflict = Data(#"{"error":{".tag":"path","path":{".tag":"conflict","conflict":{".tag":"folder"}}}}"#.utf8)
        var traffic: [Script.Step] = [.init(.token, offline), .init(.account, Self.personalAccount()), rootListing]
        traffic += [.init(.metadata, mode == .changedRoot ? Data() : Self.missing,
            argument: ["path": destination], status: mode == .changedRoot ? 422 : 409)]
        switch mode {
        case .created:
            let response = Data(("{\"metadata\":" + Self.withoutTag(item) + "}").utf8)
            traffic += [.init(.newFolder, response, argument: ["path": destination]),
                        .init(.metadata, Data(item.utf8), argument: ["path": "id:created"]), occupant]
        case .lateConflict:
            traffic += [.init(.newFolder, conflict, argument: ["path": destination], status: 409), occupant]
        case .lostReply:
            traffic += [.init(.newFolder, Data(), argument: ["path": destination], status: 503)]
        case .changedRoot, .missingGrant: break
        }
        let wire = Script(traffic, personalRoot: "1842"), session = Self.session(wire)
        let page = try await session.connect(auth.consent, callback: auth.callback)
        #expect(page.canCreateFolders && !page.canCreateFiles && !page.canCreateItems)
        await #expect(throws: DropboxFailure.newItemsUnavailable) {
            _ = try await session.createNewItem(.textFile, named: "Refused.txt", in: page, history: history)
        }
        let create = { try await session.createNewItem(.folder, named: name, in: page, history: history) }
        switch mode {
        case .created: #expect(try await create() == .created)
        case .lateConflict: #expect(try await create() == .nameInUse)
        case .lostReply: #expect(try await create() == .needsReview)
        case .changedRoot: await #expect(throws: DropboxFailure.personalAccessUnavailable) { _ = try await create() }
        case .missingGrant: break
        }
        let first = await (wire.count, wire.writes)
        #expect(first == (0, mode == .changedRoot ? 0 : 1))
        let pending = try await session.pendingPublications(in: page, history: history)
        #expect(pending.count == (mode == .lostReply ? 1 : 0))
        guard mode == .lostReply || mode == .created else { return }
        let vault = try DropboxSavedConnection(appKey: "generatedappkey", backend: GeneratedLoginKeychain(), access: .personalDropbox)
        try await session.rememberSignIn(in: vault)
        await session.disconnect()
        var coldTraffic: [Script.Step] = [.init(.token, Self.token(scope: writeScope),
            argument: ["grant_type": "refresh_token", "scope": writeScope]), .init(.account, Self.personalAccount()), rootListing]
        if mode == .lostReply { coldTraffic.append(occupant) }
        let folder = Script.Step(.metadata, Data(Self.folder.utf8), argument: ["path": "id:reports"])
        coldTraffic += [folder, .init(.list, Self.list([]), argument: ["path": "id:reports"]), folder]
        let coldWire = Script(coldTraffic, personalRoot: "1842"), cold = Self.session(coldWire)
        let reconnected = try await cold.connectSaved(from: vault, matching: page.reconnectIdentity)
        #expect(reconnected.canCreateFolders && !reconnected.canCreateFiles)
        if mode == .lostReply {
            let records = try await cold.pendingPublications(in: reconnected, history: history)
            let record = try #require(records.first)
            #expect(try await cold.checkPublication(record, in: reconnected, history: history) == .requestedShapeVisible)
        }
        let nested = try await cold.openFolder(#require(reconnected.items.first), from: reconnected)
        #expect(!nested.canCreateFolders && !nested.canCreateFiles)
        await #expect(throws: DropboxFailure.newItemsUnavailable) {
            _ = try await cold.createNewItem(.folder, named: "Refused", in: nested, history: history)
        }
        let checked = await (coldWire.count, coldWire.writes)
        #expect(checked == (0, 0))
    }

    enum PersonalFileResult: CaseIterable, Sendable { case uploaded, emptyText, identicalCollision, lostReply, unverifiedSharing }

    @Test(arguments: PersonalFileResult.allCases)
    func personalDropboxAddsOnlyOneNameAndVerifiesThePublishedBytes(_ mode: PersonalFileResult) async throws {
        let directory = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = DropboxPublicationHistory(stateDirectory: directory)
        let auth = try DropboxConsent.generated(rememberingSignIn: true, access: .personalDropbox, personalFileAccess: .topLevel)
        #expect(auth.consent.requestedScopes.contains("files.content.write"))
        #expect(throws: DropboxFailure.invalidConfiguration) { try DropboxConsent.generated(personalFileAccess: .topLevel) }
        let writeScope = "account_info.read files.metadata.read files.content.read files.content.write"
        let offline = Data(#"{"access_token":"generated-bearer","token_type":"bearer","expires_in":3600,"scope":"\#(writeScope)","refresh_token":"generated-file-grant","account_id":"dbid:generated"}"#.utf8)
        let name = "Added.txt", path = "/Added.txt", itemID = "id:added", revision = "0123456789abcdef"
        let bytes = mode == .emptyText ? Data() : Data("one generated upload\n".utf8)
        let digest = try DropboxContentHash.compute(bytes)
        let file = #"{".tag":"file","id":"\#(itemID)","name":"\#(name)","path_lower":"/added.txt","size":\#(bytes.count),"rev":"\#(revision)","content_hash":"\#(digest)","has_explicit_shared_members":false}"#
        let readback = [Script.Step(.metadata, Data(file.utf8), argument: ["path": itemID], checksSharing: true),
            .init(.download, bytes, argument: ["path": "rev:" + revision], downloadMetadata: Self.withoutTag(file)),
            .init(.metadata, Data(file.utf8), argument: ["path": itemID], checksSharing: true),
            .init(.metadata, Data(file.utf8), argument: ["path": path], checksSharing: true)]
        let vacant = Script.Step(.metadata, Self.missing, argument: ["path": path], status: 409)
        let listed = Script.Step(.list, Self.list([Self.folder]), argument: ["path": ""])
        var steps: [Script.Step] = [.init(.token, offline), .init(.account, Self.personalAccount()), listed]
        if mode != .emptyText { steps.append(vacant) }
        steps.append(vacant)
        switch mode {
        case .uploaded, .emptyText, .unverifiedSharing:
            steps += [.init(.upload, Data(Self.withoutTag(file).utf8), argument: ["path": path], uploading: bytes),
                .init(.metadata, Data(file.utf8), argument: ["path": itemID])]
            if mode == .unverifiedSharing {
                let sharing = file.replacingOccurrences(of: #""has_explicit_shared_members":false"#, with: #""has_explicit_shared_members":true"#)
                steps.append(.init(.metadata, Data(sharing.utf8), argument: ["path": itemID], checksSharing: true))
            } else { steps += readback }
        case .identicalCollision:
            let occupied = Data(#"{"error":{".tag":"path","path":{".tag":"conflict","conflict":{".tag":"file"}}}}"#.utf8)
            steps += [.init(.upload, occupied, argument: ["path": path], status: 409, uploading: bytes),
                .init(.metadata, Data(file.utf8), argument: ["path": path])]
        case .lostReply:
            steps.append(.init(.upload, Data(), argument: ["path": path], status: 503, uploading: bytes))
        }
        let wire = Script(steps, personalRoot: "1842"), session = Self.session(wire)
        let page = try await session.connect(auth.consent, callback: auth.callback)
        #expect(page.canAddPersonalFiles && !page.canCreateFiles && !page.canCreateFolders)
        await #expect(throws: DropboxFailure.newItemsUnavailable) {
            _ = try await session.createNewItem(.folder, named: "Refused", in: page, history: history)
        }
        let local = directory.appendingPathComponent("Source.txt")
        try bytes.write(to: local, options: .withoutOverwriting)
        let source = try await DropboxUploadSelection.observe(local, excluding: [], retaining: true)
        await #expect(throws: DropboxFailure.newItemsUnavailable) {
            _ = try await session.uploadNewFiles([source], excluding: [], in: page, history: history, confirming: { true }, reporting: { _, _ in })
        }
        let outcome = if mode == .emptyText {
            try await session.createNewItem(.textFile, named: name, in: page, history: history)
        } else {
            try await session.uploadNewFile(source, named: name, excluding: [], in: page, history: history)
        }
        switch mode {
        case .uploaded, .emptyText: #expect(outcome == .created)
        case .identicalCollision: #expect(outcome == .nameInUse)
        case .lostReply, .unverifiedSharing: #expect(outcome == .needsReview)
        }
        let initial = await (wire.count, wire.writes)
        let preserved = try Data(contentsOf: local) == bytes
        #expect(initial == (0, 1) && preserved)
        let pending = try await session.pendingPublications(in: page, history: history)
        #expect(pending.count == (outcome == .needsReview ? 1 : 0))
        guard mode == .lostReply else { return }
        let vault = try DropboxSavedConnection(appKey: "generatedappkey", backend: GeneratedLoginKeychain(), access: .personalDropbox)
        try await session.rememberSignIn(in: vault)
        await session.disconnect()
        let folder = Script.Step(.metadata, Data(Self.folder.utf8), argument: ["path": "id:reports"])
        let identity = [.init(.token, Self.token(scope: writeScope),
            argument: ["grant_type": "refresh_token", "scope": writeScope]), .init(.account, Self.personalAccount()), listed] as [Script.Step]
        let coldWire = Script(identity + [folder, .init(.list, Self.list([]), argument: ["path": "id:reports"]), folder,
            .init(.metadata, Data(file.utf8), argument: ["path": path])] + readback, personalRoot: "1842")
        let cold = Self.session(coldWire)
        let reconnected = try await cold.connectSaved(from: vault, matching: page.reconnectIdentity)
        #expect(reconnected.canAddPersonalFiles && !reconnected.canCreateFolders && !reconnected.canCreateFiles)
        let nested = try await cold.openFolder(#require(reconnected.items.first), from: reconnected)
        #expect(!nested.canAddPersonalFiles)
        await #expect(throws: DropboxFailure.newItemsUnavailable) {
            _ = try await cold.uploadNewFile(source, named: "Unwanted.txt", excluding: [], in: nested, history: history)
        }
        let records = try await cold.pendingPublications(in: nested, history: history)
        let firstRecord = try #require(records.first)
        #expect(try await cold.checkPublication(firstRecord, in: nested, history: history) == .requestedShapeVisible)
        let checked = await (coldWire.count, coldWire.writes)
        #expect(checked == (0, 0))
    }

    enum PersonalFolderFiles: CaseIterable, Sendable { case created, lostReply, parentBecameShared, driveCopy }

    @Test(arguments: PersonalFolderFiles.allCases)
    func personalDropboxAddsNewFileOnlyInsideTheCheckedFolder(_ mode: PersonalFolderFiles) async throws {
        let directory = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = DropboxPublicationHistory(stateDirectory: directory)
        let auth = try DropboxConsent.generated(rememberingSignIn: true, access: .personalDropbox, personalFileAccess: .personalFolders)
        let scope = "account_info.read files.metadata.read files.content.read files.content.write"
        let token = Data(#"{"access_token":"generated-bearer","token_type":"bearer","expires_in":3600,"scope":"\#(scope)","refresh_token":"generated-file-grant","account_id":"dbid:generated"}"#.utf8)
        let parent = "id:reports", name = "Added.txt", target = "id:reports/Added.txt", id = "id:added"
        let revision = "0123456789abcdef", hash = DropboxPublicationIntent.emptyContentHash
        let file = #"{".tag":"file","id":"\#(id)","name":"\#(name)","path_lower":"/reports/added.txt","size":0,"rev":"\#(revision)","content_hash":"\#(hash)","has_explicit_shared_members":false}"#
        let fileBytes = Data(file.utf8), read = Script.Step(.metadata, fileBytes, argument: ["path": id], checksSharing: true)
        let folder = Script.Step(.metadata, Data(Self.folder.utf8), argument: ["path": parent])
        let rootListing = Script.Step(.list, Self.list([Self.folder]), argument: ["path": ""])
        let browse = [folder, .init(.list, Self.list([]), argument: ["path": parent]), folder]
        let readback = [folder, read, .init(.download, Data(), argument: ["path": "rev:" + revision], downloadMetadata: Self.withoutTag(file)),
            folder, read, .init(.metadata, fileBytes, argument: ["path": target], checksSharing: true), folder]
        var steps: [Script.Step] = [.init(.token, token), .init(.account, Self.personalAccount()), rootListing]
        steps += browse
        let vacant = Script.Step(.metadata, Self.missing, argument: ["path": target], status: 409)
        if mode == .driveCopy { steps += [folder, vacant] }
        steps.append(vacant)
        switch mode {
        case .parentBecameShared:
            let shared = Self.folder.dropLast() + #","sharing_info":{"read_only":false}}"#
            steps.append(.init(.metadata, Data(shared.utf8), argument: ["path": parent]))
        case .lostReply:
            steps += [folder, .init(.upload, Data(), argument: ["path": target], status: 503, uploading: Data())]
        case .created, .driveCopy:
            steps += [folder, .init(.upload, Data(Self.withoutTag(file).utf8), argument: ["path": target], uploading: Data()),
                .init(.metadata, fileBytes, argument: ["path": id])] + readback
        }
        let wire = Script(steps, personalRoot: "1842"), session = Self.session(wire)
        let home = try await session.connect(auth.consent, callback: auth.callback)
        let selected = try await session.openFolder(#require(home.items.first), from: home)
        #expect(selected.canAddPersonalFiles && !selected.canCreateFiles && !selected.canCreateFolders)
        if mode == .parentBecameShared {
            await #expect(throws: DropboxFailure.changed) {
                _ = try await session.createNewItem(.textFile, named: name, in: selected, history: history)
            }
        } else if mode == .driveCopy {
            let source = GoogleDriveDropboxFileCopy(destinationPage: selected.id, name: name, check: { read, current in
                guard await current() else { throw GoogleDriveFailure.changed }
                return read ? Data() : nil
            })
            #expect(try await session.copyFromGoogleDrive(source, named: name, in: selected, history: history) { true } == .created)
        } else {
            let result = try await session.createNewItem(.textFile, named: name, in: selected, history: history)
            #expect(result == (mode == .created ? .created : .needsReview))
        }
        let pending = try await session.pendingPublications(in: selected, history: history)
        let warm = await (wire.count, wire.writes)
        #expect(warm == (0, mode == .parentBecameShared ? 0 : 1))
        #expect(pending.count == (mode == .lostReply ? 1 : 0))
        guard mode == .lostReply else { return }

        let vault = try DropboxSavedConnection(appKey: "generatedappkey", backend: GeneratedLoginKeychain(), access: .personalDropbox)
        try await session.rememberSignIn(in: vault)
        await session.disconnect()
        let reconnect: [Script.Step] = [.init(.token, Self.token(scope: scope),
            argument: ["grant_type": "refresh_token", "scope": scope]), .init(.account, Self.personalAccount()), rootListing]
        let coldWire = Script(reconnect + browse + [folder, .init(.metadata, fileBytes, argument: ["path": target])]
            + readback, personalRoot: "1842")
        let cold = Self.session(coldWire)
        let reopened = try await cold.connectSaved(from: vault, matching: home.reconnectIdentity)
        let records = try await cold.pendingPublications(in: reopened, history: history)
        let record = try #require(records.first)
        #expect(try await cold.checkPublication(record, in: reopened, history: history) == .folderUnconfirmed)
        let sameFolder = try await cold.openFolder(#require(reopened.items.first), from: reopened)
        #expect(sameFolder.canAddPersonalFiles)
        #expect(try await cold.checkPublication(record, in: sameFolder, history: history) == .requestedShapeVisible)
        let coldCounts = await (coldWire.count, coldWire.writes)
        #expect(coldCounts == (0, 0))
    }

    enum FolderTabCase: CaseIterable, Sendable { case opened, cancelled, movedDuringList }

    @Test(arguments: FolderTabCase.allCases)
    func checksDropboxFolderIdentityAndKeepsTheNewTabIndependent(_ mode: FolderTabCase) async throws {
        let folder = Script.Step(.metadata, Data(Self.folder.utf8), argument: ["path": "id:reports"])
        let list = Script.Step(.list, Self.list([Self.child]), argument: ["path": "id:reports"])
        var steps = Self.connecting + [.init(.list, Self.list([Self.folder, Self.file]), argument: ["path": ""])]
        switch mode {
        case .opened: steps += [folder, list, folder, folder, list, folder]
        case .cancelled: break
        case .movedDuringList:
            let changed = Self.folder.replacingOccurrences(of: "/reports", with: "/moved/reports")
            steps += [folder, list, .init(.metadata, Data(changed.utf8), argument: ["path": "id:reports"])]
        }
        let wire = Script(steps), session = Self.session(wire)
        let auth = try DropboxConsent.generated()
        let origin = try await session.connect(auth.consent, callback: auth.callback)
        let selected = try #require(origin.items.first), file = try #require(origin.items.last)
        #expect(origin.canOpenFolderInNewTab(selected) && !origin.canOpenFolderInNewTab(file))
        await #expect(throws: DropboxFailure.changed) { try await session.openFolderInNewTab(file, in: origin) }
        if mode == .opened {
            let branch = try await session.openFolderInNewTab(selected, in: origin)
            #expect(branch.matches(selected, from: origin) && !branch.matches(file, from: origin))
            #expect(!branch.page.canCreateFiles && branch.page.path.map(\.name) == ["Dropbox", "Reports"])
            await #expect(throws: DropboxFailure.changed) { try await session.list(branch.page.folder) }
            await session.disconnect()
            let refreshed = try await branch.session.list(branch.page.folder)
            #expect(refreshed.folder == branch.page.folder && refreshed.id != branch.page.id && refreshed.items.map(\.name) == ["Child.txt"])
            await branch.session.disconnect()
        } else {
            await #expect(throws: DropboxFailure.changed) {
                try await session.openFolderInNewTab(selected, in: origin) { mode != .cancelled }
            }
        }
        #expect(await wire.count == 0)
    }

    @Test func accountStorageUsesTheMatchingAllocationAndRejectsStalePages() async throws {
        let script = Script([.init(.token, Self.token()),
            .init(.account, Data(#"{"account_id":"dbid:generated","disabled":false,"name":{"display_name":"  Generated Account  "}}"#.utf8)),
            .init(.list, Self.list([])),
            .init(.spaceUsage, Data(#"{"used":19,"allocation":{".tag":"individual","allocated":12}}"#.utf8)),
            .init(.spaceUsage, Data(#"{"used":19,"allocation":{".tag":"team","used":99,"allocated":101}}"#.utf8)),
            .init(.spaceUsage, Data(#"{"used":19,"allocation":{".tag":"team","allocated":101}}"#.utf8)),
            .init(.list, Self.list([])),
        ])
        let session = Self.session(script)
        let auth = try DropboxConsent.generated()
        let displayed = try await session.connect(auth.consent, callback: auth.callback)
        #expect(displayed.accountDisplayName == "Generated Account")
        #expect(try await session.checkAccountStorage(in: displayed) == .personal(used: 19, allocated: 12))
        #expect(try await session.checkAccountStorage(in: displayed) == .team(used: 99, allocated: 101))
        await #expect(throws: DropboxFailure.unexpectedReply) { try await session.checkAccountStorage(in: displayed) }
        #expect(try await session.list(displayed.folder).accountDisplayName == displayed.accountDisplayName)
        await #expect(throws: DropboxFailure.changed) { try await session.checkAccountStorage(in: displayed) }
        #expect(await script.count == 0)
        #expect(await script.writes == 0)
    }

    @Test func remembersOnlyTheOptedInDropboxGrantAndChecksTheExactAccountOnReconnect() async throws {
        let keychain = GeneratedLoginKeychain()
        let firstVault = try DropboxSavedConnection(appKey: "generatedappkey", backend: keychain)
        let auth = try DropboxConsent.generated(rememberingSignIn: true)
        let url = try #require(URLComponents(url: auth.consent.authorizationURL, resolvingAgainstBaseURL: false))
        #expect(url.queryItems?.first(where: { $0.name == "token_access_type" })?.value == "offline")
        let refresh = "saved-generated+token"
        let scope = "account_info.read files.metadata.read files.content.read"
        let offline = Data(#"{"access_token":"generated-bearer","token_type":"bearer","expires_in":900,"scope":"\#(scope)","refresh_token":"\#(refresh)","account_id":"dbid:generated"}"#.utf8)
        let newAccess = Data(#"{"access_token":"generated-bearer","token_type":"bearer","expires_in":900,"scope":"\#(scope)"}"#.utf8)
        let account = Data(#"{"account_id":"dbid:generated","disabled":false}"#.utf8)
        let first = Script([
            .init(.token, offline, argument: ["grant_type": "authorization_code"]),
            .init(.account, account), .init(.list, Self.list([])),
        ])
        let signIn = Self.session(first)
        let original = try await signIn.connect(auth.consent, callback: auth.callback, nickname: "  Project copies ")
        #expect(original.connectionNickname == "Project copies")
        #expect(try await !firstVault.hasSavedConnection())
        try await signIn.rememberSignIn(in: firstVault)
        await #expect(throws: DropboxFailure.savedConnectionExists) { try await signIn.rememberSignIn(in: firstVault) }
        await signIn.disconnect()
        #expect(await first.count == 0)

        let coldVault = try DropboxSavedConnection(appKey: "generatedappkey", backend: keychain)
        let anotherBuild = try DropboxSavedConnection(appKey: "othergeneratedappkey", backend: keychain)
        let personalVault = try DropboxSavedConnection(appKey: "generatedappkey", backend: keychain, access: .personalDropbox)
        let readsBeforeShortcut = keychain.credentialReadCount
        let shortcut = try #require(try await coldVault.savedShortcut())
        #expect(shortcut.nickname == "Project copies" && shortcut.access == .appFolder)
        #expect(try await personalVault.savedShortcut() == nil)
        await #expect(throws: DropboxFailure.savedConnectionUnavailable) { try await personalVault.load(matching: shortcut) }
        #expect(try await coldVault.hasSavedConnection())
        #expect(try await !anotherBuild.hasSavedConnection())
        #expect(keychain.credentialReadCount == readsBeforeShortcut)
        let exactRefresh: Script.Step = .init(.token, newAccess, argument: ["grant_type": "refresh_token",
            "refresh_token": refresh, "client_id": "generatedappkey", "scope": scope])
        let cold = Script([exactRefresh, .init(.account, account), .init(.list, Self.list([]))])
        let resumed = Self.session(cold)
        let page = try await resumed.connectSaved(from: coldVault, matching: original.reconnectIdentity, shortcut: shortcut)
        #expect(page.folder.isRoot && !page.canCreateItems && page.reconnectIdentity == original.reconnectIdentity
            && page.connectionNickname == "Project copies" && page.savedShortcut == shortcut)
        let beforeRename = try await coldVault.load()
        await resumed.disconnect()
        #expect(await cold.count == 0)

        let wrong = Script([exactRefresh, .init(.account, Data(#"{"account_id":"dbid:different","disabled":false}"#.utf8))])
        await #expect(throws: DropboxFailure.savedAccountChanged) {
            try await Self.session(wrong).connectSaved(from: coldVault, nickname: "Different account")
        }
        #expect(await wrong.count == 0)
        #expect(try await coldVault.load().grant.nickname == "Project copies")
        let noRefresh = Script([])
        let different = DropboxReconnectIdentity(account: Data(repeating: 0, count: 32))
        await #expect(throws: DropboxFailure.reconnectAccountChanged) {
            try await Self.session(noRefresh).connectSaved(from: coldVault, matching: different)
        }
        #expect(await noRefresh.writes == 0)
        let fresh = try DropboxConsent.generated()
        let freshWrong = Script([.init(.token, newAccess),
            .init(.account, Data(#"{"account_id":"dbid:different","disabled":false}"#.utf8))])
        await #expect(throws: DropboxFailure.reconnectAccountChanged) {
            try await Self.session(freshWrong).connect(fresh.consent, callback: fresh.callback, matching: original.reconnectIdentity)
        }
        #expect(await freshWrong.count == 0)
        #expect(try await coldVault.hasSavedConnection())
        let rename = Script([exactRefresh, .init(.account, account), .init(.list, Self.list([]))])
        let renamed = try await Self.session(rename).connectSaved(from: coldVault, matching: original.reconnectIdentity,
            nickname: "Work archives")
        let replaced = try await coldVault.load()
        #expect(renamed.connectionNickname == "Work archives" && replaced.grant.nickname == "Work archives"
            && replaced.grant.refreshToken == refresh && replaced.item.bindingDigest != beforeRename.item.bindingDigest)
        let revised = try #require(try await coldVault.savedShortcut())
        #expect(revised == renamed.savedShortcut && revised != shortcut)
        let readsAfterRename = keychain.credentialReadCount
        await #expect(throws: DropboxFailure.savedConnectionUnavailable) { try await coldVault.load(matching: shortcut) }
        await #expect(throws: DropboxFailure.savedConnectionUnavailable) { try await coldVault.forget(matching: shortcut) }
        try await coldVault.requireCurrent(revised)
        #expect(keychain.credentialReadCount == readsAfterRename)
        await #expect(throws: DropboxFailure.savedConnectionUnavailable) {
            try await coldVault.updateNickname(beforeRename, to: "Stale name")
        }
        #expect(try await coldVault.load().grant.nickname == "Work archives")
        try await coldVault.forget(matching: revised)
        #expect(try await !coldVault.hasSavedConnection())
        let noRequest = Script([])
        await #expect(throws: DropboxFailure.savedConnectionMissing) { try await Self.session(noRequest).connectSaved(from: coldVault) }
    }

    @Test func aSessionSignInCannotSaveOrAcceptAnUnrequestedRefreshToken() async throws {
        let vault = try DropboxSavedConnection(appKey: "generatedappkey", backend: GeneratedLoginKeychain())
        let auth = try DropboxConsent.generated()
        let switchAccount = try DropboxConsent(appKey: "generatedappkey", confirmingAccount: true)
        let options = URLComponents(url: switchAccount.authorizationURL, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(options.contains(.init(name: "force_reapprove", value: "true"))
            && options.contains(.init(name: "token_access_type", value: "online"))
            && !options.contains { $0.name == "force_reauthentication" })
        let script = Script(Self.connecting + [.init(.list, Self.list([]))])
        let plain = Self.session(script)
        _ = try await plain.connect(auth.consent, callback: auth.callback)
        await #expect(throws: DropboxFailure.savedConnectionUnavailable) { try await plain.rememberSignIn(in: vault) }
        #expect(try await !vault.hasSavedConnection())
        await plain.disconnect()
        let unsolicited = Data(#"{"access_token":"generated-bearer","token_type":"bearer","expires_in":900,"scope":"account_info.read files.metadata.read files.content.read","refresh_token":"unrequested"}"#.utf8)
        let rejected = Script([.init(.token, unsolicited)])
        await #expect(throws: DropboxFailure.incompleteGrant) { try await Self.session(rejected).connect(auth.consent, callback: auth.callback) }
        #expect(await rejected.count == 0)
    }

    @Test func refusesRepeatedCursorsAndChangedFolderDuringRead() async throws {
        let auth = try DropboxConsent.generated()
        let looping = Script(Self.connecting + [
            .init(.list, Self.list([], cursor: "same", more: true)),
            .init(.continueList, Self.list([], cursor: "same", more: true)),
        ])
        await #expect(throws: DropboxFailure.unexpectedReply) {
            try await Self.session(looping).connect(auth.consent, callback: auth.callback)
        }
        #expect(await looping.count == 0)
        let redirected = Self.folder.replacingOccurrences(of: "/reports", with: "/other/reports")
        let replaced = Script(Self.connecting + [
            .init(.list, Self.list([Self.folder, Self.child])),
            .init(.metadata, Data(Self.folder.utf8)),
            .init(.list, Self.list([Self.child])),
            .init(.metadata, Data(redirected.utf8)),
        ])
        let session = Self.session(replaced)
        let root = try await session.connect(auth.consent, callback: auth.callback)
        #expect(root.isIncomplete && root.items.map(\.name) == ["Reports"])
        let item = try #require(root.items.first)
        await #expect(throws: DropboxFailure.changed) { try await session.openFolder(item, from: root) }
        #expect(await replaced.count == 0)
    }

    @Test func checksDropboxContentHashAcrossBlockBoundaries() throws {
        #expect(try DropboxContentHash.compute(Data()) == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        var input = Data(repeating: 65, count: 4 << 20)
        input.append(Data("\nB".utf8))
        #expect(try DropboxContentHash.compute(input) == "4f449a6df2b5ae097d1d663576a8a2bf098c02c72304de18c87f5942abd6f839")
    }

    @Test func expresslyGrantedCreationUsesNoRenameAndStrictAddForAnEmptyTextFile() async throws {
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let history = DropboxPublicationHistory(stateDirectory: fixture)
        let name = "Café.txt"
        let emptyFile = """
            {".tag":"file","name":"\(name)","id":"id:added","path_lower":"/café.txt","size":0,
             "rev":"0123456789abcdef","content_hash":"\(DropboxPublicationIntent.emptyContentHash)"}
            """
        let addedFolder = "{\"metadata\":" + Self.folder + "}"
        let transport = Script(Self.connecting(allowingNewItems: true) + [
            .init(.list, Self.list([])),
            .init(.metadata, Self.missing, argument: ["path": "/Reports"], status: 409),
            .init(.newFolder, Data(addedFolder.utf8), argument: ["path": "/Reports"]),
            .init(.metadata, Data(Self.folder.utf8), argument: ["path": "id:reports"]),
            .init(.metadata, Self.missing, argument: ["path": "/" + name], status: 409),
            .init(.upload, Data(Self.withoutTag(emptyFile).utf8), argument: ["path": "/" + name]),
            .init(.metadata, Data(emptyFile.utf8), argument: ["path": "id:added"]),
        ])
        let session = Self.session(transport)
        let consent = try DropboxConsent.generated(allowingNewItems: true)
        let page = try await session.connect(consent.consent, callback: consent.callback)
        #expect(page.canCreateItems)
        #expect(try await session.createNewItem(.folder, named: "Reports", in: page, history: history) == .created)
        #expect(try await session.createNewItem(.textFile, named: name, in: page, history: history) == .created)
        #expect(try await session.pendingPublications(in: page, history: history).isEmpty)
        #expect(await transport.count == 0)
        #expect(await transport.writes == 2)
    }

    @Test func nestedDropboxFileCreationUsesTheCheckedFolderIDAndRetainsAColdOutcome() async throws {
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let history = DropboxPublicationHistory(stateDirectory: fixture)
        let destination = "id:reports/Nested.txt"
        let published = """
            {".tag":"file","id":"id:nested","name":"Nested.txt","path_lower":"/reports/nested.txt","size":0,
             "rev":"0123456789abcdef","content_hash":"\(DropboxPublicationIntent.emptyContentHash)"}
            """
        let parent = Script.Step(.metadata, Data(Self.folder.utf8), argument: ["path": "id:reports"])
        let ready: [Script.Step] = Self.connecting(allowingNewItems: true) + [
            .init(.list, Self.list([Self.folder])), parent, .init(.list, Self.list([]), argument: ["path": "id:reports"]), parent,
        ]
        let uncertainPath = "id:reports/Unconfirmed.txt"
        let transport = Script(ready + [
            .init(.metadata, Self.missing, argument: ["path": destination], status: 409), parent,
            .init(.upload, Data(Self.withoutTag(published).utf8), argument: ["path": destination]),
            .init(.metadata, Data(published.utf8), argument: ["path": "id:nested"]),
            .init(.metadata, Data(published.utf8), argument: ["path": destination]), parent,
            .init(.metadata, Self.missing, argument: ["path": uncertainPath], status: 409), parent,
            .init(.upload, Data(), argument: ["path": uncertainPath], status: 503),
        ])
        let session = Self.session(transport), auth = try DropboxConsent.generated(allowingNewItems: true)
        let root = try await session.connect(auth.consent, callback: auth.callback)
        let chosen = try #require(root.items.first)
        let nested = try await session.openFolder(chosen, from: root)
        #expect(nested.canCreateFiles && !nested.canCreateItems)
        await #expect(throws: DropboxFailure.newItemsUnavailable) {
            try await session.createNewItem(.folder, named: "Another", in: nested, history: history)
        }
        #expect(try await session.createNewItem(.textFile, named: "Nested.txt", in: nested, history: history) == .created)
        #expect(try await session.createNewItem(.textFile, named: "Unconfirmed.txt", in: nested, history: history) == .needsReview)
        let pending = try await session.pendingPublications(in: nested, history: history)
        #expect(pending.map(\.title) == ["Unconfirmed.txt in Reports"])
        #expect(await transport.writes == 2)
        #expect(await transport.count == 0)
        await session.disconnect()

        let cold = Script(Self.connecting + [
            .init(.list, Self.list([Self.folder])), parent,
            .init(.metadata, Self.missing, argument: ["path": uncertainPath], status: 409), parent,
            .init(.metadata, Data(Self.folder.replacingOccurrences(of: "/reports", with: "/moved").utf8),
                argument: ["path": "id:reports"]),
        ])
        let coldSession = Self.session(cold), coldAuth = try DropboxConsent.generated()
        let coldRoot = try await coldSession.connect(coldAuth.consent, callback: coldAuth.callback)
        let coldHistory = DropboxPublicationHistory(stateDirectory: fixture)
        let record = try #require(try await coldSession.pendingPublications(in: coldRoot, history: coldHistory).first)
        #expect(try await coldSession.checkPublication(record, in: coldRoot, history: coldHistory) == .nameVacant)
        #expect(try await coldSession.checkPublication(record, in: coldRoot, history: coldHistory) == .folderUnconfirmed)
        #expect(try await coldSession.pendingPublications(in: coldRoot, history: coldHistory).map(\.id) == [record.id])
        #expect(await cold.writes == 0)
        #expect(await cold.count == 0)
    }

    @Test func newlySharedDropboxParentRefusesNestedPublicationBeforeContentSend() async throws {
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let history = DropboxPublicationHistory(stateDirectory: fixture)
        let parent = Script.Step(.metadata, Data(Self.folder.utf8), argument: ["path": "id:reports"])
        let sharedParent = Self.folder.replacingOccurrences(of: "}", with: #","sharing_info":{"read_only":false}}"#)
        let transport = Script(Self.connecting(allowingNewItems: true) + [
            .init(.list, Self.list([Self.folder])), parent, .init(.list, Self.list([])), parent,
            .init(.metadata, Self.missing, argument: ["path": "id:reports/Secret.txt"], status: 409),
            .init(.metadata, Data(sharedParent.utf8), argument: ["path": "id:reports"]),
        ])
        let session = Self.session(transport), auth = try DropboxConsent.generated(allowingNewItems: true)
        let root = try await session.connect(auth.consent, callback: auth.callback)
        let folder = try #require(root.items.first)
        let nested = try await session.openFolder(folder, from: root)
        #expect(nested.canCreateFiles)
        await #expect(throws: DropboxFailure.changed) {
            try await session.createNewItem(.textFile, named: "Secret.txt", in: nested, history: history)
        }
        #expect(try await session.pendingPublications(in: nested, history: history).isEmpty)
        #expect(await transport.writes == 0)
        #expect(await transport.count == 0)
    }

    @Test func checkedRenamePreservesTheExactFileAndUsesOneNonReplacingRequest() async throws {
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let history = DropboxPublicationHistory(stateDirectory: fixture)
        let file = Self.readableFile(bytes: 23)
        let new = Self.renamedFile(file)
        let occupant = Self.folder.replacingOccurrences(of: "Reports", with: "Taken.txt")
            .replacingOccurrences(of: "/reports", with: "/taken.txt")
        let transport = Script(Self.connecting(allowingNewItems: true) + [
            .init(.list, Self.list([file, occupant])),
        ] + Self.renamePreparation(file) + [
            .init(.rename, Data(("{\"metadata\":" + new + "}").utf8), argument: ["from_path": "id:note", "to_path": "/Renamed.txt"]),
            Self.checkedMetadata(new, at: "id:note"),
            Self.checkedMetadata(new, at: "/Renamed.txt"),
            .init(.metadata, Self.missing, argument: ["path": "/Note.txt"], status: 409),
        ])
        let session = Self.session(transport)
        let consent = try DropboxConsent.generated(allowingNewItems: true)
        let page = try await session.connect(consent.consent, callback: consent.callback)
        let item = try #require(page.items.first { $0.canRename })
        await #expect(throws: DropboxFailure.caseOnlyRename) {
            try await session.renameFile(item, named: "NOTE.txt", in: page, history: history)
        }
        await #expect(throws: DropboxFailure.nameInUse) {
            try await session.renameFile(item, named: "Taken.txt", in: page, history: history)
        }
        #expect(try await session.renameFile(item, named: "Renamed.txt", in: page, history: history) == .created)
        #expect(try await session.pendingPublications(in: page, history: history).isEmpty)
        #expect(await transport.writes == 1)
        #expect(await transport.count == 0)
    }

    @Test func interruptedRenameBlocksSameIDAndBothNamesAndCanBeCheckedWithoutResubmission() async throws {
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let history = DropboxPublicationHistory(stateDirectory: fixture)
        let file = Self.readableFile(bytes: 23)
        let new = Self.renamedFile(file)
        let transport = Script(Self.connecting(allowingNewItems: true) + [.init(.list, Self.list([file]))]
            + Self.renamePreparation(file) + [
                .init(.rename, Data(), argument: ["from_path": "id:note", "to_path": "/Renamed.txt"], status: 503),
            ])
        let consent = try DropboxConsent.generated(allowingNewItems: true)
        let session = Self.session(transport)
        let page = try await session.connect(consent.consent, callback: consent.callback)
        let item = try #require(page.items.first)
        #expect(try await session.renameFile(item, named: "Renamed.txt", in: page, history: history) == .needsReview)
        #expect(await transport.writes == 1)
        #expect(await transport.count == 0)
        await session.disconnect()

        let coldTransport = Script(Self.connecting(allowingNewItems: true) + [
            .init(.list, Self.list([new])),
            Self.checkedMetadata(new, at: "/Renamed.txt"),
            Self.checkedMetadata(new, at: "id:note"),
            Self.checkedMetadata(new, at: "id:note"),
            Self.checkedMetadata(new, at: "/Renamed.txt"),
            .init(.metadata, Self.missing, argument: ["path": "/Note.txt"], status: 409),
        ])
        let cold = Self.session(coldTransport)
        let coldPage = try await cold.connect(consent.consent, callback: consent.callback)
        let current = try #require(coldPage.items.first)
        await #expect(throws: DropboxFailure.publicationNeedsReview) {
            try await cold.renameFile(current, named: "Third.txt", in: coldPage, history: history)
        }
        await #expect(throws: DropboxFailure.publicationNeedsReview) {
            try await cold.createNewItem(.textFile, named: "Note.txt", in: coldPage, history: history)
        }
        let records = try await cold.pendingPublications(in: coldPage, history: history)
        let review = try #require(records.first)
        #expect(records.count == 1 && review.title == "Note.txt → Renamed.txt")
        #expect(try await cold.checkPublication(review, in: coldPage, history: history) == .renamedFileVisible)
        try await cold.clearPublication(review, in: coldPage, history: history)
        #expect(try await cold.pendingPublications(in: coldPage, history: history).isEmpty)
        #expect(await coldTransport.writes == 0)
        #expect(await coldTransport.count == 0)
    }

    @Test func changedSharingAndDeclinedApprovalCannotSubmitDropboxRename() async throws {
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let history = DropboxPublicationHistory(stateDirectory: fixture)
        let file = Self.readableFile(bytes: 23)
        let transport = Script(Self.connecting(allowingNewItems: true) + [.init(.list, Self.list([file]))]
            + Array(Self.renamePreparation(file).prefix(2)) + [Self.checkedMetadata(file, at: "/Note.txt", shared: true)])
        let consent = try DropboxConsent.generated(allowingNewItems: true)
        let session = Self.session(transport)
        let page = try await session.connect(consent.consent, callback: consent.callback)
        let item = try #require(page.items.first)
        await #expect(throws: DropboxFailure.changed) {
            try await session.renameFile(item, named: "Renamed.txt", in: page, history: history) { false }
        }
        await #expect(throws: DropboxFailure.changed) {
            try await session.renameFile(item, named: "Renamed.txt", in: page, history: history)
        }
        #expect(try await session.pendingPublications(in: page, history: history).isEmpty)
        #expect(await transport.writes == 0)
        #expect(await transport.count == 0)
    }

    enum SubfolderRename: CaseIterable, Sendable { case verified, lateCollision, movedParent, lostReply, stopped }

    @Test(arguments: SubfolderRename.allCases)
    func renamesOneCheckedDropboxSubfolderFileByIDAndKeepsUnsettledActivity(_ mode: SubfolderRename) async throws {
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let history = DropboxPublicationHistory(stateDirectory: fixture)
        let before = Self.readableFile(bytes: 23).replacingOccurrences(of: "/note.txt", with: "/reports/note.txt")
        let after = Self.renamedFile(before)
        let new = "id:reports/Renamed.txt", old = "id:reports/Note.txt"
        let sourceID = "id:note", parentID = "id:reports"
        let parent = Script.Step(.metadata, Data(Self.folder.utf8), argument: ["path": parentID])
        let moved = Script.Step(.metadata, Data(Self.folder.replacingOccurrences(of: "Reports", with: "Moved")
            .replacingOccurrences(of: "/reports", with: "/elsewhere").utf8), argument: ["path": parentID])
        let originalCheck = [parent, Self.checkedMetadata(before, at: "/reports/Note.txt"),
            Self.checkedMetadata(before, at: sourceID), parent]
        let lookup = { (path: String) in Script.Step(.metadata, Self.missing, argument: ["path": path], status: 409) }
        let verify = [parent, Self.checkedMetadata(after, at: sourceID), Self.checkedMetadata(after, at: new), lookup(old), parent]
        let root = Script.Step(.list, Self.list([Self.folder]))
        let nested = [parent, .init(.list, Self.list([before]), argument: ["path": parentID]), parent]
        var steps = Self.connecting(allowingNewItems: true) + [root] + nested + originalCheck + [lookup(new)]
        if mode == .movedParent {
            steps.append(moved)
        } else {
            steps += originalCheck
            let (status, body) = switch mode {
            case .lateCollision: (409, #"{"error":{".tag":"to","to":{".tag":"conflict"}}}"#)
            case .lostReply: (503, "")
            default: (200, "{\"metadata\":" + after + "}")
            }
            steps.append(.init(.rename, Data(body.utf8), argument: ["from_path": sourceID, "to_path": new], status: status))
            if mode == .verified { steps += verify + [parent] }
            if mode == .lateCollision {
                let existing = after.replacingOccurrences(of: sourceID, with: "id:occupant")
                steps += [.init(.metadata, Data(existing.utf8), argument: ["path": new])] + originalCheck
            }
        }
        let wire = Script(steps)
        let session = DropboxSession(http: .init { request, limit in
            let result = try await wire.send(request, limit: limit)
            if mode == .stopped, request.url == DropboxEndpoint.rename.url { try await Task.sleep(for: .seconds(5)) }
            return result
        })
        let auth = try DropboxConsent.generated(allowingNewItems: true)
        let listing = try await session.connect(auth.consent, callback: auth.callback)
        let page = try await session.openFolder(#require(listing.items.first), from: listing)
        let file = try #require(page.items.first)
        #expect(file.canRename && page.canCreateFiles && !page.canCreateItems)
        let work = { try await session.renameFile(file, named: "Renamed.txt", in: page, history: history) }
        switch mode {
        case .verified: #expect(try await work() == .created)
        case .lateCollision: #expect(try await work() == .nameInUse)
        case .movedParent: await #expect(throws: DropboxFailure.changed) { try await work() }
        case .lostReply: #expect(try await work() == .needsReview)
        case .stopped:
            let task = Task { try await work() }
            for _ in 0..<200 {
                if await wire.writes != 0 { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(await wire.writes == 1)
            task.cancel()
            #expect(try await task.value == .needsReview)
        }
        #expect(await wire.writes == (mode == .movedParent ? 0 : 1))
        #expect(await wire.count == 0)
        let canReview = mode == .lostReply || mode == .stopped
        #expect(try await session.pendingPublications(in: page, history: history).count == (canReview ? 1 : 0))
        await session.disconnect()
        guard canReview else { return }
        let coldWire = Script(Self.connecting + [root] + verify + [moved])
        let cold = Self.session(coldWire)
        let readOnly = try DropboxConsent.generated()
        let reopened = try await cold.connect(readOnly.consent, callback: readOnly.callback)
        let record = try #require(try await cold.pendingPublications(in: reopened, history: history).first)
        #expect(record.intent.version == 7 && record.title == "Reports / Note.txt → Renamed.txt")
        #expect(try await cold.checkPublication(record, in: reopened, history: history) == .renamedFileVisible)
        #expect(try await cold.checkPublication(record, in: reopened, history: history) == .folderUnconfirmed)
        #expect(await coldWire.writes == 0)
        #expect(await coldWire.count == 0)
        await cold.disconnect()
    }

    enum PaneMove: CaseIterable, Sendable { case verified, occupied, lateCollision, shared, staleReceiver, lostReply }

    @Test(arguments: PaneMove.allCases)
    func movesOnlyTheCheckedDropboxFileBetweenCurrentFolders(_ mode: PaneMove) async throws {
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let history = DropboxPublicationHistory(stateDirectory: fixture)
        let incoming = #"{".tag":"folder","id":"id:incoming","name":"Incoming","path_lower":"/incoming"}"#
        let before = Self.readableFile(bytes: 23).replacingOccurrences(of: "/note.txt", with: "/reports/note.txt")
        let after = before.replacingOccurrences(of: "/reports/note.txt", with: "/incoming/note.txt")
        let occupied = after.replacingOccurrences(of: "id:note", with: "id:other")
        let parentA = Script.Step(.metadata, Data(Self.folder.utf8), argument: ["path": "id:reports"])
        let parentB = Script.Step(.metadata, Data(incoming.utf8), argument: ["path": "id:incoming"])
        let parents = [parentA, parentB]
        let namedTarget = "id:incoming/Note.txt"
        let root = Script.Step(.list, Self.list([Self.folder, incoming]))
        let missing = { (path: String) in Script.Step(.metadata, Self.missing, argument: ["path": path], status: 409) }
        let old = [Self.checkedMetadata(before, at: "/reports/Note.txt"), Self.checkedMetadata(before, at: "id:note")]
        let currentSource = parents + old + parents
        let readback = parents + [Self.checkedMetadata(after, at: "id:note"), Self.checkedMetadata(after, at: namedTarget),
            missing("id:reports/Note.txt")] + parents
        var sourceSteps = Self.connecting(allowingNewItems: true) + [root, parentA,
            .init(.list, Self.list([before]), argument: ["path": "id:reports"]), parentA]
        var receiverSteps = Self.connecting(allowingNewItems: true) + [root, parentB,
            .init(.list, Self.list(mode == .occupied ? [occupied] : []), argument: ["path": "id:incoming"]), parentB]
        switch mode {
        case .occupied: break
        case .shared:
            sourceSteps += parents + [Self.checkedMetadata(before, at: "/reports/Note.txt", shared: true)]
        case .staleReceiver:
            sourceSteps += parents
            receiverSteps.append(root)
        default:
            sourceSteps += currentSource + [missing(namedTarget)] + currentSource
            let (status, body) = switch mode {
            case .lateCollision: (409, #"{"error":{".tag":"to","to":{".tag":"conflict"}}}"#)
            case .lostReply: (503, "")
            default: (200, "{\"metadata\":" + after + "}")
            }
            sourceSteps.append(.init(.rename, Data(body.utf8), argument: ["from_path": "id:note", "to_path": namedTarget], status: status))
            if mode == .verified { sourceSteps += readback + parents }
            if mode == .lateCollision {
                sourceSteps += [.init(.metadata, Data(occupied.utf8), argument: ["path": namedTarget])] + currentSource
            }
        }
        let wire = Script(sourceSteps), peer = Script(receiverSteps)
        let source = Self.session(wire), receiver = Self.session(peer)
        let first = try DropboxConsent.generated(allowingNewItems: true), second = try DropboxConsent.generated(allowingNewItems: true)
        let sourceRoot = try await source.connect(first.consent, callback: first.callback)
        let receiverRoot = try await receiver.connect(second.consent, callback: second.callback)
        let displayed = try await source.openFolder(#require(sourceRoot.items.first { $0.name == "Reports" }), from: sourceRoot)
        let target = try await receiver.openFolder(#require(receiverRoot.items.first { $0.name == "Incoming" }), from: receiverRoot)
        let file = try #require(displayed.items.first)
        #expect(displayed.canMoveFile(file, to: target) && !displayed.canMoveFile(file, to: displayed))
        if mode == .staleReceiver { _ = try await receiver.list(receiverRoot.folder) }
        let move = { try await source.moveFile(file, in: displayed, to: target, using: receiver, history: history) { true } }
        switch mode {
        case .verified: #expect(try await move() == .created)
        case .occupied: await #expect(throws: DropboxFailure.nameInUse) { try await move() }
        case .lateCollision: #expect(try await move() == .nameInUse)
        case .shared, .staleReceiver: await #expect(throws: DropboxFailure.changed) { try await move() }
        case .lostReply: #expect(try await move() == .needsReview)
        }
        let submitted = mode == .verified || mode == .lostReply || mode == .lateCollision
        let sourceCalls = await (wire.writes, wire.count), peerCalls = await (peer.writes, peer.count)
        #expect(sourceCalls == (submitted ? 1 : 0, 0) && peerCalls == (0, 0))
        let pending = try await source.pendingPublications(in: displayed, history: history)
        #expect(pending.count == (mode == .lostReply ? 1 : 0))
        await source.disconnect()
        await receiver.disconnect()
        guard mode == .lostReply else { return }
        let coldWire = Script(Self.connecting + [root] + readback)
        let cold = Self.session(coldWire), readOnly = try DropboxConsent.generated()
        let reopened = try await cold.connect(readOnly.consent, callback: readOnly.callback)
        let record = try #require(try await cold.pendingPublications(in: reopened, history: history).first)
        #expect(record.title == "Move Note.txt · Reports → Incoming" && record.intent.version == 10)
        for parent in [record.intent.folder, record.intent.moveFrom] {
            let neighboringWrite = DropboxPublicationIntent(account: record.intent.account, kind: .textFile,
                name: "NOTE.txt", uploadedByteCount: nil, uploadedHash: nil, folder: parent)
            #expect(record.intent.overlaps(neighboringWrite) && neighboringWrite.overlaps(record.intent))
        }
        #expect(try await cold.checkPublication(record, in: reopened, history: history) == .movedFileVisible)
        let coldCalls = await (coldWire.writes, coldWire.count)
        #expect(coldCalls == (0, 0))
        await cold.disconnect()
    }

    enum EmptyFolderMove: CaseIterable, Sendable { case verified, populated, lateChild, lostReply }

    @Test(arguments: EmptyFolderMove.allCases)
    func movesOnlyACheckedEmptyDropboxFolderBetweenCurrentPanes(_ mode: EmptyFolderMove) async throws {
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let history = DropboxPublicationHistory(stateDirectory: fixture)
        let incoming = #"{".tag":"folder","id":"id:incoming","name":"Incoming","path_lower":"/incoming"}"#
        let before = #"{".tag":"folder","id":"id:archive","name":"Archive","path_lower":"/reports/archive"}"#
        let after = before.replacingOccurrences(of: "/reports/", with: "/incoming/")
        let child = Self.readableFile(bytes: 23).replacingOccurrences(of: "/note.txt", with: "/reports/archive/note.txt")
        func item(_ metadata: String, at path: String) -> Script.Step {
            .init(.metadata, Data(metadata.utf8), argument: ["path": path])
        }
        func missing(_ path: String) -> Script.Step {
            .init(.metadata, Self.missing, argument: ["path": path], status: 409)
        }
        func emptyFolderProbe(_ entries: [String]) -> Script.Step {
            .init(.list, Self.list(entries), argument: ["path": "id:archive"], checksEmptyFolder: true)
        }
        let parentA = item(Self.folder, at: "id:reports"), parentB = item(incoming, at: "id:incoming")
        let parents = [parentA, parentB]
        let original = "id:reports/Archive", destination = "id:incoming/Archive"
        let root = Script.Step(.list, Self.list([Self.folder, incoming]))
        let source = parents + [item(before, at: original), item(before, at: "id:archive")]
        let checked = source + [emptyFolderProbe([]), item(before, at: "id:archive")] + parents
        let readback = [item(after, at: destination), missing(original)] + parents
        var requests = Self.connecting(allowingNewItems: true) + [root, parentA,
            .init(.list, Self.list([before]), argument: ["path": "id:reports"]), parentA]
        if mode == .populated { requests += source + [emptyFolderProbe([child])] }
        else {
            requests += checked + [missing(destination)] + checked
            let lost = mode == .lostReply
            requests += [.init(.rename, lost ? Data() : Data(("{\"metadata\":" + after + "}").utf8),
                argument: ["from_path": "id:archive", "to_path": destination], status: lost ? 503 : 200)]
            if !lost {
                let children = mode == .lateChild ? [child.replacingOccurrences(of: "/reports/", with: "/incoming/")] : []
                requests += parents + [item(after, at: "id:archive"), emptyFolderProbe(children)]
                if mode == .verified { requests += readback + parents }
            }
        }
        let wire = Script(requests), peer = Script(Self.connecting(allowingNewItems: true) + [root, parentB,
            .init(.list, Self.list([]), argument: ["path": "id:incoming"]), parentB])
        let session = Self.session(wire), receiver = Self.session(peer)
        let first = try DropboxConsent.generated(allowingNewItems: true), second = try DropboxConsent.generated(allowingNewItems: true)
        let rootA = try await session.connect(first.consent, callback: first.callback)
        let rootB = try await receiver.connect(second.consent, callback: second.callback)
        let visible = try await session.openFolder(#require(rootA.items.first { $0.name == "Reports" }), from: rootA)
        let target = try await receiver.openFolder(#require(rootB.items.first { $0.name == "Incoming" }), from: rootB)
        let selected = try #require(visible.items.first)
        #expect(visible.canMoveEmptyFolder(selected, to: target) && !visible.canMoveFile(selected, to: target))
        let submit = { try await session.moveEmptyFolder(selected, in: visible, to: target, using: receiver, history: history) { true } }
        switch mode {
        case .verified: #expect(try await submit() == .created)
        case .populated: await #expect(throws: DropboxFailure.renameRequiresEmptyFolder) { try await submit() }
        case .lateChild, .lostReply: #expect(try await submit() == .needsReview)
        }
        let calls = await (wire.writes, wire.count, peer.count)
        #expect(calls == (mode == .populated ? 0 : 1, 0, 0))
        let retained = try await session.pendingPublications(in: visible, history: history)
        let unconfirmed = mode == .lateChild || mode == .lostReply
        #expect(retained.count == (unconfirmed ? 1 : 0))
        await session.disconnect()
        await receiver.disconnect()
        guard unconfirmed else { return }
        let coldWire = Script(Self.connecting + [root] + parents + [item(after, at: "id:archive")] + readback)
        let cold = Self.session(coldWire), authorization = try DropboxConsent.generated()
        let reopened = try await cold.connect(authorization.consent, callback: authorization.callback)
        let review = try #require(try await cold.pendingPublications(in: reopened, history: history).first)
        #expect(review.intent.version == 15 && review.title == "Move Archive · Reports → Incoming")
        #expect(try await cold.checkPublication(review, in: reopened, history: history) == .movedFolderVisible)
        let recovery = await (coldWire.writes, coldWire.count)
        #expect(recovery == (0, 0))
        await cold.disconnect()
    }

    enum EmptyFolderRename: CaseIterable, Sendable { case root, nested, shared, nonempty, incomplete, lateCollision, lostReply, childAfterMove }

    @Test(arguments: EmptyFolderRename.allCases)
    func renamesOnlyAConfirmedEmptyDropboxFolderAndChecksUnsettledLocation(_ mode: EmptyFolderRename) async throws {
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let history = DropboxPublicationHistory(stateDirectory: fixture)
        let nested = mode == .nested || mode == .lostReply
        let parentPath = nested ? "/reports" : "", parentReference = nested ? "id:reports" : ""
        let sourceID = "id:workspace", old = parentReference + "/Workspace", new = parentReference + "/Renamed Workspace"
        let before = #"{".tag":"folder","id":"\#(sourceID)","name":"Workspace","path_lower":"\#(parentPath)/workspace"}"#
        let after = before.replacingOccurrences(of: "Workspace", with: "Renamed Workspace")
            .replacingOccurrences(of: "/workspace", with: "/renamed workspace")
        let shared = String(before.dropLast()) + #", "parent_shared_folder_id":"generated-share"}"#
        let child = Self.readableFile(bytes: 12).replacingOccurrences(of: "/note.txt", with: parentPath + "/workspace/note.txt")
        let lookup = { (path: String) in Script.Step(.metadata, Self.missing, argument: ["path": path], status: 409) }
        let metadata = { (body: String, path: String) in Script.Step(.metadata, Data(body.utf8), argument: ["path": path]) }
        let probe = { (rows: [String], more: Bool) in
            Script.Step(.list, Self.list(rows, more: more), argument: ["path": sourceID], checksEmptyFolder: true)
        }
        let parent = nested ? [metadata(Self.folder, parentReference)] : []
        let root = Script.Step(.list, Self.list(nested ? [Self.folder] : [mode == .shared ? shared : before]))
        let initialList = !nested ? [] : parent + [.init(.list, Self.list([before]), argument: ["path": parentReference])] + parent
        let firstSource = parent + [metadata(before, old), metadata(before, sourceID)]
        let source = firstSource + [probe([], false), metadata(before, sourceID)] + parent
        var steps = Self.connecting(allowingNewItems: true) + [root] + initialList
        switch mode {
        case .shared: break
        case .nonempty, .incomplete:
            steps += firstSource + [probe(mode == .nonempty ? [child] : [], mode == .incomplete)]
        default:
            steps += source + [lookup(new)] + source
            let (status, body) = switch mode {
            case .lateCollision: (409, #"{"error":{".tag":"to","to":{".tag":"conflict"}}}"#)
            case .lostReply: (503, "")
            default: (200, "{\"metadata\":" + after + "}")
            }
            steps.append(.init(.rename, Data(body.utf8), argument: ["from_path": sourceID, "to_path": new], status: status))
            switch mode {
            case .root, .nested:
                steps += parent + [metadata(after, sourceID), probe([], false), metadata(after, new), lookup(old)] + parent + parent
            case .lateCollision:
                steps += [metadata(after.replacingOccurrences(of: sourceID, with: "id:occupant"), new)] + source
            case .childAfterMove:
                steps += parent + [metadata(after, sourceID), probe([child], false)]
            default: break
            }
        }
        let wire = Script(steps), session = Self.session(wire)
        let auth = try DropboxConsent.generated(allowingNewItems: true)
        let top = try await session.connect(auth.consent, callback: auth.callback)
        let page = if nested { try await session.openFolder(#require(top.items.first), from: top) } else { top }
        let selected = try #require(page.items.first)
        #expect(selected.isFolder && selected.canRename == (mode != .shared) && page.canCreateFiles)
        let perform = { try await session.renameEmptyFolder(selected, named: "Renamed Workspace", in: page, history: history) }
        switch mode {
        case .shared: await #expect(throws: DropboxFailure.renameUnavailable) { try await perform() }
        case .nonempty, .incomplete: await #expect(throws: DropboxFailure.renameRequiresEmptyFolder) { try await perform() }
        case .root, .nested: #expect(try await perform() == .created)
        case .lateCollision: #expect(try await perform() == .nameInUse)
        case .lostReply, .childAfterMove: #expect(try await perform() == .needsReview)
        }
        let wrote = mode != .shared && mode != .nonempty && mode != .incomplete
        let needsReview = mode == .lostReply || mode == .childAfterMove
        #expect(await wire.writes == (wrote ? 1 : 0))
        #expect(await wire.count == 0)
        #expect(try await session.pendingPublications(in: page, history: history).count == (needsReview ? 1 : 0))
        await session.disconnect()
        guard needsReview else { return }
        let coldWire = Script(Self.connecting + [.init(.list, Self.list([]))] + parent
            + [metadata(after, sourceID), metadata(after, new), lookup(old)] + parent)
        let cold = Self.session(coldWire), readOnly = try DropboxConsent.generated()
        let reopened = try await cold.connect(readOnly.consent, callback: readOnly.callback)
        let record = try #require(try await cold.pendingPublications(in: reopened, history: history).first)
        #expect(record.intent.version == (nested ? 9 : 8))
        #expect(try await cold.checkPublication(record, in: reopened, history: history) == .renamedFolderVisible)
        #expect(await coldWire.writes == 0)
        #expect(await coldWire.count == 0)
        await cold.disconnect()
    }

    @Test(arguments: [false, true])
    func renamesTheSelectedDropboxFolderWithoutReadingChildren(_ losesReply: Bool) async throws {
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let history = DropboxPublicationHistory(stateDirectory: fixture)
        let id = "id:workspace", original = "/Workspace", renamed = "/Renamed Workspace"
        let before = #"{".tag":"folder","id":"id:workspace","name":"Workspace","path_lower":"/workspace"}"#
        let after = before.replacingOccurrences(of: "Workspace", with: "Renamed Workspace")
            .replacingOccurrences(of: "/workspace", with: "/renamed workspace")
        func found(_ data: String, at path: String) -> Script.Step {
            .init(.metadata, Data(data.utf8), argument: ["path": path])
        }
        func missing(_ path: String) -> Script.Step {
            .init(.metadata, Self.missing, argument: ["path": path], status: 409)
        }
        let source = [found(before, at: original), found(before, at: id), found(before, at: id)]
        let verification = [found(after, at: id), found(after, at: renamed), missing(original)]
        var steps = Self.connecting(allowingNewItems: true) + [.init(.list, Self.list([before]))] + source + [missing(renamed)] + source
        let acknowledgment = losesReply ? Data() : Data(("{\"metadata\":" + after + "}").utf8)
        steps.append(.init(.rename, acknowledgment, argument: ["from_path": id, "to_path": renamed], status: losesReply ? 503 : 200))
        if !losesReply { steps += verification }
        let wire = Script(steps), session = Self.session(wire)
        let grant = try DropboxConsent.generated(allowingNewItems: true)
        let page = try await session.connect(grant.consent, callback: grant.callback)
        let selection = try #require(page.items.first)
        let outcome = try await session.renameFolder(selection, named: "Renamed Workspace", in: page, history: history)
        #expect(outcome == (losesReply ? .needsReview : .created))
        #expect(await wire.writes == 1)
        #expect(await wire.count == 0)
        await session.disconnect()
        if losesReply {
            let coldWire = Script(Self.connecting + [.init(.list, Self.list([after]))] + verification)
            let cold = Self.session(coldWire), auth = try DropboxConsent.generated()
            let reopened = try await cold.connect(auth.consent, callback: auth.callback)
            let record = try #require(try await cold.pendingPublications(in: reopened, history: history).first)
            #expect(record.intent.version == 13 && record.intent.relocationSource?.requiresEmptyFolder == false)
            #expect(try await cold.checkPublication(record, in: reopened, history: history) == .renamedFolderVisible)
            #expect(await coldWire.writes == 0)
            #expect(await coldWire.count == 0)
            await cold.disconnect()
        }
    }

    @Test(arguments: ["/folder/set/deep", "/replacement/set/deep"])
    func dropboxFolderRenameAndDescendantRecordsReserveBothRoutes(_ route: String) async throws {
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let history = DropboxPublicationHistory(stateDirectory: fixture)
        func folder(_ name: String, _ path: String, _ id: String) throws -> DropboxPublicationFolder {
            let wire = Data(#"{".tag":"folder","id":"\#(id)","name":"\#(name)","path_lower":"\#(path)"}"#.utf8)
            let row = try #require(DropboxEntry(JSONDecoder().decode(DropboxEntry.Wire.self, from: wire), expecting: .folder))
            return try #require(DropboxPublicationFolder(row))
        }
        let account = Data(repeating: 1, count: 32)
        let selected = try folder("Folder", "/folder", "id:checked")
        let parent = try folder("Deep", route, "id:unresolved")
        let rename = DropboxPublicationIntent(account: account, name: "Replacement",
            rename: .folder(selected, requiresEmpty: false))
        let child = DropboxPublicationIntent(account: account, kind: .textFile, name: "Child.txt",
            uploadedByteCount: nil, uploadedHash: nil, folder: parent)
        let reservedChild = try await history.add(child)
        await #expect(throws: DropboxFailure.publicationNeedsReview) { try await history.add(rename) }
        try await history.retire(reservedChild)
        let reservedRename = try await history.add(rename)
        await #expect(throws: DropboxFailure.publicationNeedsReview) { try await history.add(child) }
        try await history.retire(reservedRename)
    }

    enum TextDraftReadback: CaseIterable, Sendable { case small, atDraftLimit, alteredBytes }

    @Test(arguments: TextDraftReadback.allCases)
    func savesBoundDropboxDraftWithStrictRevisionAndVerifiedBytes(_ mode: TextDraftReadback) async throws {
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let history = DropboxPublicationHistory(stateDirectory: fixture)
        let large = mode != .small
        let oldText = large ? Self.sizedDraftText((64 << 10) + 1, fill: 0x61) : Data("A checked Dropbox note\n".utf8)
        let newText = large ? Self.sizedDraftText(256 << 10, fill: 0x62) : Data("Revised Dropbox draft\n".utf8)
        let old = try Self.updatedFile(oldText, revision: "0123456789abcdef")
        let new = try Self.updatedFile(newText)
        let checkedNew = Self.updateMetadata(new)
        var requests = Self.connecting(allowingNewItems: true) + [.init(.list, Self.list([old]))]
        if large { requests += Self.readText(old, bytes: oldText) }
        requests += Self.readText(old, bytes: oldText)
        for _ in 0..<3 { requests += Self.updateMetadata(old) }
        requests.append(Self.updateSubmission(new, bytes: newText))
        requests += checkedNew
        if mode == .alteredBytes {
            var different = newText
            different[different.index(before: different.endIndex)] = 0x63
            requests += Self.readText(new, bytes: different, revision: Self.updatedRevision).prefix(2)
        } else {
            requests += Self.readText(new, bytes: newText, revision: Self.updatedRevision)
            requests += checkedNew + checkedNew
        }
        let transport = Script(requests)
        let session = Self.session(transport)
        let consent = try DropboxConsent.generated(allowingNewItems: true)
        let page = try await session.connect(consent.consent, callback: consent.callback)
        let row = try #require(page.items.first)
        #expect(row.canReadDraftText)
        if large {
            #expect(!row.canReadText)
            await #expect(throws: DropboxFailure.unsupportedFile) { try await session.readText(row, in: page) }
            #expect(try await session.readTextForDraftComparison(row, in: page).encoded == oldText)
        }
        let draft = try await session.readTextForLocalDraft(row, in: page)
        let origin = try #require(draft.origin)
        #expect(draft.contents.encoded == oldText)
        let edited = try TextDocumentValue.original(newText)
        if large { #expect(edited.format.bom && edited.format.lineEnding == .crlf) }
        let reply = try await session.saveTextChanges(edited, to: origin, in: page, history: history)
        if mode == .alteredBytes {
            guard case .needsReview = reply else { Issue.record("Changed readback bytes were accepted"); return }
            let retained = try #require(try await session.pendingPublications(in: page, history: history).first)
            #expect(retained.intent.update?.byteCount == Int64(newText.count))
        } else {
            guard case .saved(let next, localRecordRetained: false) = reply else { Issue.record("The checked save was not verified"); return }
            #expect(next.original.revision == Self.updatedRevision && next.original.fileID == origin.original.fileID)
            guard case .unchanged = try await session.saveTextChanges(edited, to: next, in: page, history: history) else {
                Issue.record("Saving an unchanged draft attempted a write")
                return
            }
            #expect(try await session.pendingPublications(in: page, history: history).isEmpty)
        }
        #expect(await transport.writes == 1)
        #expect(await transport.count == 0)
    }

    @Test func oversizedDropboxDraftRefusesBeforeBodyReadOrUpdate() async throws {
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let history = DropboxPublicationHistory(stateDirectory: fixture)
        let initial = Self.sizedDraftText(256 << 10, fill: 0x61)
        let old = try Self.updatedFile(initial, revision: "0123456789abcdef")
        let oversized = Self.sizedDraftText((256 << 10) + 1, fill: 0x62)
        let other = try Self.updatedFile(oversized).replacingOccurrences(of: "id:note", with: "id:large")
            .replacingOccurrences(of: "Note.txt", with: "Large.txt").replacingOccurrences(of: "/note.txt", with: "/large.txt")
        let transport = Script(Self.connecting(allowingNewItems: true) + [.init(.list, Self.list([old, other]))]
            + Self.readText(old, bytes: initial) + Self.updateMetadata(old))
        let session = Self.session(transport)
        let consent = try DropboxConsent.generated(allowingNewItems: true)
        let page = try await session.connect(consent.consent, callback: consent.callback)
        let largeRow = try #require(page.items.first { $0.name == "Large.txt" })
        #expect(!largeRow.canReadDraftText)
        await #expect(throws: DropboxFailure.unsupportedFile) { try await session.readTextForLocalDraft(largeRow, in: page) }
        await #expect(throws: DropboxFailure.unsupportedFile) { try await session.readTextForDraftComparison(largeRow, in: page) }
        let row = try #require(page.items.first { $0.name == "Note.txt" })
        let original = try await session.readTextForLocalDraft(row, in: page)
        #expect(original.contents.encoded == initial)
        let origin = try #require(original.origin)
        let edited = try TextDocumentValue.original(oversized)
        await #expect(throws: DropboxFailure.draftTooLarge) {
            try await session.saveTextChanges(edited, to: origin, in: page, history: history)
        }
        let utf16 = try TextDocumentValue.edited("A local UTF-16 draft", format: .init(bom: true, lineEnding: .lf, encoding: .utf16LittleEndian))
        await #expect(throws: DropboxFailure.unsupportedText) {
            try await session.saveTextChanges(utf16, to: origin, in: page, history: history)
        }
        #expect(try await session.pendingPublications(in: page, history: history).isEmpty)
        #expect(await transport.writes == 0)
        #expect(await transport.downloads == 1)
        #expect(await transport.count == 0)
    }

    enum PersonalTextSave: CaseIterable, Sendable { case disabled, shared, changed, verified, lostReply }

    @Test(arguments: PersonalTextSave.allCases)
    func personalDropboxSavesOnlyAReviewedTopLevelTextRevision(_ mode: PersonalTextSave) async throws {
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let oldText = Data("A checked Dropbox note\n".utf8)
        let newText = Data("Revised Dropbox draft\n".utf8)
        let old = Self.readableFile(bytes: oldText.count), new = try Self.updatedFile(newText)
        let scope = "account_info.read files.metadata.read files.content.read files.content.write"
        let auth = try DropboxConsent.generated(access: .personalDropbox, personalFileAccess: mode == .disabled ? .personalFolders : .disabled,
            allowingPersonalTextUpdates: mode != .disabled)
        #expect(auth.consent.requestedScopes.contains("files.content.write"))
        #expect(throws: DropboxFailure.invalidConfiguration) { try DropboxConsent.generated(allowingPersonalTextUpdates: true) }
        var requests: [Script.Step] = [.init(.token, Self.token(scope: scope)), .init(.account, Self.personalAccount()),
            .init(.list, Self.list([old]), argument: ["path": ""])]
        requests += Self.readText(old, bytes: oldText)
        switch mode {
        case .disabled: break
        case .shared: requests.append(Self.checkedMetadata(old, at: "/Note.txt", shared: true))
        case .changed, .verified, .lostReply:
            requests += Self.updateMetadata(old) + Self.updateMetadata(old)
            if mode == .changed { requests.append(Self.checkedMetadata(new, at: "/Note.txt")) }
            else {
                requests += Self.updateMetadata(old)
                requests.append(Self.updateSubmission(new, bytes: newText, status: mode == .lostReply ? 503 : 200))
                if mode == .verified {
                    requests += Self.updateMetadata(new) + Self.readText(new, bytes: newText, revision: Self.updatedRevision) + Self.updateMetadata(new)
                }
            }
        }
        let transport = Script(requests, personalRoot: "1842"), session = Self.session(transport)
        let history = DropboxPublicationHistory(stateDirectory: fixture)
        let page = try await session.connect(auth.consent, callback: auth.callback)
        #expect(page.canSaveOriginalText == (mode != .disabled))
        #expect(!page.canCreateFiles && !page.canCreateFolders && (mode == .disabled) == page.canAddPersonalFiles)
        let row = try #require(page.items.first)
        let captured = try await session.readTextForLocalDraft(row, in: page)
        let edited = try TextDocumentValue.original(newText)
        #expect(captured.contents.encoded == oldText)
        if mode == .shared || mode == .disabled {
            #expect(captured.origin == nil)
            #expect(await transport.writes == 0)
            #expect(await transport.count == 0)
            return
        }
        let origin = try #require(captured.origin)
        if mode == .changed {
            await #expect(throws: DropboxFailure.changed) { try await session.saveTextChanges(edited, to: origin, in: page, history: history) }
            #expect(await transport.writes == 0)
        } else {
            let outcome = try await session.saveTextChanges(edited, to: origin, in: page, history: history)
            if mode == .verified {
                guard case .saved(let next, localRecordRetained: false) = outcome else { Issue.record("No verified revision"); return }
                #expect(next.original.fileID == origin.original.fileID && next.original.revision == Self.updatedRevision)
            } else {
                guard case .needsReview = outcome else { Issue.record("The submitted result lost its local review"); return }
                let readOnly = try DropboxConsent.generated(access: .personalDropbox)
                let coldWire = Script([.init(.token, Self.token()), .init(.account, Self.personalAccount()),
                    .init(.list, Self.list([new]), argument: ["path": ""])] + Self.updateMetadata(new), personalRoot: "1842")
                let cold = Self.session(coldWire), connected = try await cold.connect(readOnly.consent, callback: readOnly.callback)
                #expect(!connected.canSaveOriginalText)
                let reviews = try await cold.pendingPublications(in: connected, history: history)
                #expect(reviews.count == 1)
                let review = try #require(reviews.first)
                #expect(try await cold.checkPublication(review, in: connected, history: history) == .updatedRevisionVisible)
                #expect(await coldWire.writes == 0)
                #expect(await coldWire.count == 0)
            }
            #expect(await transport.writes == 1)
        }
        if mode != .lostReply { #expect(try await session.pendingPublications(in: page, history: history).isEmpty) }
        #expect(await transport.count == 0)
    }

    enum PersonalNestedTextSave: CaseIterable, Sendable {
        case disabled, sharedAncestor, replacedAncestor, changedFile, conflict, verified, lostReply
    }

    @Test(arguments: PersonalNestedTextSave.allCases)
    func personalDropboxSavesOnlyTheCheckedNestedTextRevision(_ mode: PersonalNestedTextSave) async throws {
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let history = DropboxPublicationHistory(stateDirectory: fixture)
        let oldBytes = Data("A checked Dropbox note\n".utf8), newBytes = Data("Updated in the nested Dropbox folder.\n".utf8)
        let old = Self.readableFile(bytes: oldBytes.count).replacingOccurrences(of: "/note.txt", with: "/reports/nested/note.txt")
        let new = try Self.updatedFile(newBytes).replacingOccurrences(of: "/note.txt", with: "/reports/nested/note.txt")
        let nested = #"{".tag":"folder","id":"id:nested","name":"Nested","path_lower":"/reports/nested"}"#

        func folderMetadata(_ row: String, at path: String) -> Script.Step {
            .init(.metadata, Data(row.utf8), argument: ["path": path])
        }
        let reportsByName = folderMetadata(Self.folder, at: "/reports")
        let reportsByID = folderMetadata(Self.folder, at: "id:reports")
        let nestedByID = folderMetadata(nested, at: "id:nested")
        let listingChecks = [reportsByID, nestedByID]
        let ancestry = [reportsByName, reportsByID, folderMetadata(nested, at: "/reports/nested"), nestedByID]
        let replacedReports = folderMetadata(Self.folder.replacingOccurrences(of: "id:reports", with: "id:replacement"),
            at: "id:reports")
        let sharedReports = folderMetadata("{\"sharing_info\":{}," + Self.folder.dropFirst(), at: "/reports")
        let filePath = "/reports/nested/Note.txt"
        func checkedRevision(_ row: String) -> [Script.Step] {
            ancestry + [Self.checkedMetadata(row, at: filePath), Self.checkedMetadata(row, at: "id:note")] + ancestry
        }
        func readText(_ row: String, _ bytes: Data, revision: String = "0123456789abcdef") -> [Script.Step] {
            let steps = Self.readText(row, bytes: bytes, revision: revision)
            return listingChecks + steps.prefix(2) + listingChecks + [steps[2]]
        }
        let readOnlyScope = "account_info.read files.metadata.read files.content.read"
        let scope = mode == .disabled ? readOnlyScope : readOnlyScope + " files.content.write"
        let auth = try DropboxConsent.generated(access: .personalDropbox, allowingPersonalTextUpdates: mode != .disabled)
        let rootRows = Script.Step(.list, Self.list([Self.folder]), argument: ["path": ""])
        var requests: [Script.Step] = [
            .init(.token, Self.token(scope: scope)), .init(.account, Self.personalAccount()), rootRows,
            reportsByID, .init(.list, Self.list([nested]), argument: ["path": "id:reports"]), reportsByID,
        ]
        requests += listingChecks + [.init(.list, Self.list([old]), argument: ["path": "id:nested"])] + listingChecks
        requests += readText(old, oldBytes)
        switch mode {
        case .disabled: break
        case .sharedAncestor: requests.append(sharedReports)
        default:
            let unchangedRevision = checkedRevision(old)
            requests += unchangedRevision + unchangedRevision
            switch mode {
            case .replacedAncestor:
                requests += [reportsByName, replacedReports]
            case .changedFile:
                requests += ancestry + [Self.checkedMetadata(new, at: filePath)]
            case .conflict:
                let conflict = #"{"error":{".tag":"path","path":{".tag":"conflict","conflict":{".tag":"file"}}}}"#
                requests += unchangedRevision + [Self.updateSubmission(conflict, bytes: newBytes, status: 409)]
            case .verified:
                requests += unchangedRevision + [Self.updateSubmission(new, bytes: newBytes)]
                requests += checkedRevision(new) + readText(new, newBytes, revision: Self.updatedRevision) + checkedRevision(new)
            case .lostReply:
                requests += unchangedRevision + [Self.updateSubmission("", bytes: newBytes, status: 503)]
            case .disabled, .sharedAncestor: break
            }
        }

        let transport = Script(requests, personalRoot: "1842"), session = Self.session(transport)
        let root = try await session.connect(auth.consent, callback: auth.callback)
        let first = try await session.openFolder(try #require(root.items.first), from: root)
        let page = try await session.openFolder(try #require(first.items.first), from: first)
        #expect(page.canSaveOriginalText == (mode != .disabled))
        #expect(!page.canAddPersonalFiles && !page.canCreateFiles && !page.canCreateFolders)
        let draft = try await session.readTextForLocalDraft(try #require(page.items.first), in: page)
        #expect(draft.contents.encoded == oldBytes)
        if mode == .disabled || mode == .sharedAncestor {
            #expect(draft.origin == nil)
        } else {
            let origin = try #require(draft.origin)
            let replacement = try TextDocumentValue.original(newBytes)
            if mode == .replacedAncestor || mode == .changedFile {
                await #expect(throws: DropboxFailure.changed) {
                    try await session.saveTextChanges(replacement, to: origin, in: page, history: history)
                }
            } else {
                let saved = try await session.saveTextChanges(replacement, to: origin, in: page, history: history)
                switch (mode, saved) {
                case (.conflict, .conflict), (.lostReply, .needsReview): break
                case (.verified, .saved(let next, localRecordRetained: false)):
                    #expect(next.folder == page.folder && next.original.fileID == origin.original.fileID)
                    #expect(next.original.revision == Self.updatedRevision)
                default: Issue.record("Unexpected nested text save outcome")
                }
            }
        }
        let pending = try await session.pendingPublications(in: page, history: history)
        #expect(pending.count == (mode == .lostReply ? 1 : 0))
        #expect(await transport.writes == ([.conflict, .verified, .lostReply].contains(mode) ? 1 : 0))
        #expect(await transport.count == 0)

        if mode == .lostReply {
            await session.disconnect()
            let coldRequests: [Script.Step] = [
                .init(.token, Self.token()), .init(.account, Self.personalAccount()), rootRows,
                reportsByName, replacedReports, reportsByName, replacedReports,
            ]
            let coldTransport = Script(coldRequests + checkedRevision(new), personalRoot: "1842")
            let cold = Self.session(coldTransport), readOnly = try DropboxConsent.generated(access: .personalDropbox)
            let home = try await cold.connect(readOnly.consent, callback: readOnly.callback)
            #expect(!home.canSaveOriginalText)
            let reopened = try await cold.pendingPublications(in: home, history: history)
            let record = try #require(reopened.first)
            #expect(record.intent.version == 17 && record.title == "Save changes in Reports / Nested / Note.txt")
            #expect(record.intent.update?.original.revision == "0123456789abcdef")
            #expect(try await cold.checkPublication(record, in: home, history: history) == .locationUnconfirmed)
            #expect(try await cold.checkPublication(record, in: home, history: history) == .updatedRevisionVisible)
            #expect(await coldTransport.writes == 0)
            #expect(await coldTransport.count == 0)
        }
    }

    @Test(arguments: [false, true])
    func laterRevisionConflictAndUnconfirmedDropboxSaveNeverReplay(_ largeDraft: Bool) async throws {
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let history = DropboxPublicationHistory(stateDirectory: fixture)
        let oldText = largeDraft ? Self.sizedDraftText((64 << 10) + 1, fill: 0x61) : Data("A checked Dropbox note\n".utf8)
        let newText = largeDraft ? Self.sizedDraftText(256 << 10, fill: 0x62) : Data("Revised Dropbox draft\n".utf8)
        let old = try Self.updatedFile(oldText, revision: "0123456789abcdef")
        let new = try Self.updatedFile(newText)
        let conflict = #"{"error":{".tag":"path","path":{".tag":"conflict","conflict":{".tag":"file"}}}}"#
        var requests = Self.connecting(allowingNewItems: true) + [.init(.list, Self.list([old]))]
        requests += Self.readText(old, bytes: oldText)
        for _ in 0..<3 { requests += Self.updateMetadata(old) }
        requests.append(Self.updateSubmission(conflict, bytes: newText, status: 409))
        requests += Self.updateMetadata(old) + Self.updateMetadata(old)
        requests.append(Self.updateSubmission("", bytes: newText, status: 503))
        requests += Self.updateMetadata(old)
        let transport = Script(requests)
        let consent = try DropboxConsent.generated(allowingNewItems: true)
        let session = Self.session(transport)
        let page = try await session.connect(consent.consent, callback: consent.callback)
        let row = try #require(page.items.first)
        let draft = try await session.readTextForLocalDraft(row, in: page)
        let origin = try #require(draft.origin)
        let edited = try TextDocumentValue.original(newText)
        guard case .conflict = try await session.saveTextChanges(edited, to: origin, in: page, history: history),
              case .needsReview = try await session.saveTextChanges(edited, to: origin, in: page, history: history) else {
            Issue.record("Dropbox failure did not preserve precise conflict and uncertainty outcomes")
            return
        }
        await #expect(throws: DropboxFailure.publicationNeedsReview) {
            try await session.saveTextChanges(edited, to: origin, in: page, history: history)
        }
        #expect(await transport.writes == 2)
        #expect(await transport.count == 0)
        await session.disconnect()

        let coldTransport = Script(Self.connecting + [.init(.list, Self.list([new]))] + Self.updateMetadata(new))
        let cold = Self.session(coldTransport)
        let readOnly = try DropboxConsent.generated()
        let ready = try await cold.connect(readOnly.consent, callback: readOnly.callback)
        let records = try await cold.pendingPublications(in: ready, history: history)
        let record = try #require(records.first)
        #expect(records.count == 1 && record.title == "Save changes in Note.txt")
        #expect(record.intent.update?.original.byteCount == Int64(oldText.count))
        #expect(record.intent.update?.byteCount == Int64(newText.count))
        #expect(record.intent.update?.digest == (try DropboxContentHash.compute(newText)))
        #expect(try await cold.checkPublication(record, in: ready, history: history) == .updatedRevisionVisible)
        #expect(await coldTransport.writes == 0)
        #expect(await coldTransport.downloads == 0)
        #expect(await coldTransport.count == 0)
    }

    enum SavedRevisionReview: CaseIterable, Sendable {
        case retained, stillCurrent, beforeTheSave, wrongPath, missingStart, twoMatches, changedHead, sharedHead, wrongAccount
    }

    @Test(arguments: SavedRevisionReview.allCases)
    func checksEarlierDropboxSaveContentsWithoutReplaying(_ scenario: SavedRevisionReview) async throws {
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let history = DropboxPublicationHistory(stateDirectory: fixture)
        let draft = Data("Submitted text.\n".utf8)
        let originalRevision = "0123456789abcdef", submittedRevision = Self.updatedRevision
        func row(_ revision: String, bytes: Data, day: String, path: String = "/note.txt") throws -> String {
            let file = try Self.updatedFile(bytes).replacingOccurrences(of: Self.updatedRevision, with: revision)
                .replacingOccurrences(of: "/note.txt", with: path)
            return "{\"server_modified\":\"2026-11-23T\(day):00:00Z\"," + file.dropFirst()
        }
        let opened = try row(originalRevision, bytes: Data("Starting text.\n".utf8), day: "10")
        let submitted = try row(submittedRevision, bytes: draft, day: scenario == .beforeTheSave ? "09" : "11",
            path: scenario == .wrongPath ? "/other/note.txt" : "/note.txt")
        let head = if scenario == .stillCurrent { submitted }
            else { try row("2123456789abcdef", bytes: Data("Later edit.\n".utf8), day: "13") }
        var entries = [head, submitted]
        if scenario != .missingStart { entries.append(opened) }
        if scenario == .twoMatches { entries.append(try row("3123456789abcdef", bytes: draft, day: "12")) }
        let revisions = Data(#"{"entries":[\#(entries.joined(separator: ","))],"is_deleted":false,"has_more":true}"#.utf8)
        var steps = Self.connecting + [.init(.list, Self.list([head]))]
        if scenario == .sharedHead { steps.append(Self.checkedMetadata(head, at: "/Note.txt", shared: true)) }
        else if scenario != .wrongAccount { steps += Self.updateMetadata(head) }
        if ![.stillCurrent, .sharedHead, .wrongAccount].contains(scenario) {
            steps.append(.init(.listRevisions, revisions, argument: ["path": "id:note"]))
        }
        if scenario == .retained { steps += Self.updateMetadata(head) }
        if scenario == .changedHead {
            let changed = try row("4123456789abcdef", bytes: Data("Another edit.\n".utf8), day: "14")
            steps += Self.updateMetadata(changed)
        }
        let transport = Script(steps), session = Self.session(transport)
        let consent = try DropboxConsent.generated()
        let page = try await session.connect(consent.consent, callback: consent.callback)
        #expect(!page.canSaveOriginalText)
        let wire = try JSONDecoder().decode(DropboxEntry.Wire.self, from: Data(opened.utf8))
        let original = try #require(DropboxEntry(wire).flatMap { DropboxFileVersion($0) })
        let update = try DropboxContentUpdate(original: original, byteCount: Int64(draft.count), digest: DropboxContentHash.compute(draft),
            earlierRevision: scenario == .beforeTheSave ? submittedRevision : nil, personalAncestry: nil)
        let account = scenario == .wrongAccount ? Data(repeating: 0xa1, count: 32) : page.reconnectIdentity.account
        let intent = DropboxPublicationIntent(account: account, update: update, in: nil)
        do {
            let reservation = try await history.add(intent)
            withExtendedLifetime(reservation) {}
        }
        let cold = DropboxPublicationHistory(stateDirectory: fixture)
        let records = try await session.pendingPublications(in: page, history: cold)
        if scenario == .wrongAccount {
            #expect(records.isEmpty)
            await #expect(throws: DropboxFailure.changed) {
                try await session.checkPublication(.init(intent: intent), in: page, history: cold, checkingEarlierRevisions: true)
            }
        } else {
            let record = try #require(records.first)
            let expected: DropboxPublicationState = switch scenario {
            case .retained: .matchingEarlierRevision
            case .stillCurrent: .updatedRevisionVisible
            default: .locationUnconfirmed
            }
            #expect(try await session.checkPublication(record, in: page, history: cold, checkingEarlierRevisions: true) == expected)
            #expect(try await session.pendingPublications(in: page, history: cold).map(\.id) == [record.id])
        }
        #expect(await transport.writes == 0)
        #expect(await transport.count == 0)
    }

    enum NestedDraftSave: CaseIterable, Sendable { case verified, movedFolder, sharedAtOpen, lostReply, stopped }

    @Test(arguments: NestedDraftSave.allCases)
    func savesOnlyTheCheckedDropboxSubfolderRevisionAndRetainsUncertainOutcomes(_ mode: NestedDraftSave) async throws {
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let history = DropboxPublicationHistory(stateDirectory: fixture)
        let oldBytes = Data("A checked Dropbox note\n".utf8), newBytes = Data("Updated in the checked subfolder.\n".utf8)
        let old = Self.readableFile(bytes: oldBytes.count).replacingOccurrences(of: "/note.txt", with: "/reports/note.txt")
        let new = try Self.updatedFile(newBytes).replacingOccurrences(of: "/note.txt", with: "/reports/note.txt")
        let folder = Script.Step(.metadata, Data(Self.folder.utf8), argument: ["path": "id:reports"])
        let moved = Script.Step(.metadata, Data(Self.folder.replacingOccurrences(of: "Reports", with: "Moved")
            .replacingOccurrences(of: "/reports", with: "/moved").utf8), argument: ["path": "id:reports"])
        let shared = Script.Step(.metadata, Data(("{\"sharing_info\":{}," + Self.folder.dropFirst()).utf8), argument: ["path": "id:reports"])
        func byNameAndID(_ file: String) -> [Script.Step] {
            [Self.checkedMetadata(file, at: "/reports/Note.txt"), Self.checkedMetadata(file, at: "id:note")]
        }
        func read(_ file: String, _ bytes: Data, _ revision: String) -> [Script.Step] {
            let selection = Self.readText(file, bytes: bytes, revision: revision)
            return [folder] + selection.prefix(2) + [folder, selection[2]]
        }
        let readback = [folder] + byNameAndID(new) + [folder]
        let before = [folder] + byNameAndID(old)
        var steps = Self.connecting(allowingNewItems: true) + [.init(.list, Self.list([Self.folder])), folder,
            .init(.list, Self.list([old]), argument: ["path": "id:reports"]), folder]
        steps += read(old, oldBytes, "0123456789abcdef")
        if mode == .sharedAtOpen { steps.append(shared) }
        else {
            steps += before + before
            if mode == .movedFolder { steps.append(moved) }
            else {
                steps += before
                steps.append(Self.updateSubmission(mode == .lostReply ? "" : new, bytes: newBytes, status: mode == .lostReply ? 503 : 200))
                if mode == .verified { steps += readback + read(new, newBytes, Self.updatedRevision) + readback }
            }
        }
        let script = Script(steps)
        let session = DropboxSession(http: .init { request, limit in
            let result = try await script.send(request, limit: limit)
            if mode == .stopped, request.url == DropboxEndpoint.upload.url { try await Task.sleep(for: .seconds(5)) }
            return result
        })
        let grant = try DropboxConsent.generated(allowingNewItems: true)
        let root = try await session.connect(grant.consent, callback: grant.callback)
        let page = try await session.openFolder(try #require(root.items.first), from: root)
        #expect(page.canCreateFiles && !page.canCreateItems)
        let draft = try await session.readTextForLocalDraft(try #require(page.items.first), in: page)
        #expect(draft.contents.encoded == oldBytes)
        if mode == .sharedAtOpen {
            #expect(draft.origin == nil)
        } else {
            let origin = try #require(draft.origin)
            let replacement = try TextDocumentValue.original(newBytes)
            await #expect(throws: DropboxFailure.changed) {
                try await session.saveTextChanges(replacement, to: origin, in: root, history: history)
            }
            if mode == .movedFolder {
                await #expect(throws: DropboxFailure.changed) {
                    try await session.saveTextChanges(replacement, to: origin, in: page, history: history)
                }
            } else if mode == .verified {
                let saved = try await session.saveTextChanges(replacement, to: origin, in: page, history: history)
                guard case .saved(let next, localRecordRetained: false) = saved else { Issue.record("Expected verified subfolder save"); return }
                #expect(next.folder == page.folder && next.original.fileID == origin.original.fileID && next.original.revision == Self.updatedRevision)
            } else {
                let save = Task { try await session.saveTextChanges(replacement, to: origin, in: page, history: history) }
                if mode == .stopped {
                    for _ in 0..<200 {
                        if await script.writes > 0 { break }
                        try await Task.sleep(for: .milliseconds(5))
                    }
                    #expect(await script.writes == 1)
                    save.cancel()
                }
                guard case .needsReview = try await save.value else { Issue.record("Expected a submitted change to remain in review"); return }
            }
        }
        let uncertain = mode == .lostReply || mode == .stopped
        let pending = try await session.pendingPublications(in: page, history: history)
        #expect(pending.count == (uncertain ? 1 : 0))
        #expect(await script.writes == (uncertain || mode == .verified ? 1 : 0))
        #expect(await script.count == 0)
        if uncertain {
            await session.disconnect()
            let coldScript = Script(Self.connecting + [.init(.list, Self.list([Self.folder]))] + readback)
            let cold = Self.session(coldScript), readOnly = try DropboxConsent.generated()
            let reopened = try await cold.connect(readOnly.consent, callback: readOnly.callback)
            let record = try #require(try await cold.pendingPublications(in: reopened, history: history).first)
            #expect(record.intent.version == 6 && record.title == "Save changes in Reports / Note.txt")
            #expect(try await cold.checkPublication(record, in: reopened, history: history) == .updatedRevisionVisible)
            #expect(await coldScript.count == 0)
            #expect(await coldScript.writes == 0)
        }
    }

    @Test func uncertainCreationKeepsAnAccountBoundRecordAndColdCheckNeverResubmits() async throws {
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let history = DropboxPublicationHistory(stateDirectory: fixture)
        let transport = Script(Self.connecting(allowingNewItems: true) + [
            .init(.list, Self.list([])),
            .init(.metadata, Self.missing, status: 409),
            .init(.metadata, Self.missing, status: 409),
            .init(.newFolder, Data(), status: 503),
        ])
        let session = Self.session(transport)
        let consent = try DropboxConsent.generated(allowingNewItems: true)
        let page = try await session.connect(consent.consent, callback: consent.callback)
        await #expect(throws: DropboxFailure.changed) {
            try await session.createNewItem(.folder, named: "Reports", in: page, history: history) { false }
        }
        #expect(await transport.writes == 0)
        #expect(try await session.createNewItem(.folder, named: "Reports", in: page, history: history) == .needsReview)
        await #expect(throws: DropboxFailure.publicationNeedsReview) {
            try await session.createNewItem(.folder, named: "reports", in: page, history: history)
        }
        #expect(await transport.writes == 1)
        #expect(await transport.count == 0)
        await session.disconnect()

        let coldHTTP = Script(Self.connecting + [
            .init(.list, Self.list([])),
            .init(.metadata, Data(Self.folder.utf8), argument: ["path": "/Reports"]),
        ])
        let cold = Self.session(coldHTTP)
        let readOnly = try DropboxConsent.generated()
        let resumed = try await cold.connect(readOnly.consent, callback: readOnly.callback)
        let records = DropboxPublicationHistory(stateDirectory: fixture)
        let record = try #require(try await cold.pendingPublications(in: resumed, history: records).first)
        #expect(try await cold.checkPublication(record, in: resumed, history: records) == .requestedShapeVisible)
        #expect(try await cold.pendingPublications(in: resumed, history: records).map(\.id) == [record.id])
        try await cold.clearPublication(record, in: resumed, history: records)
        #expect(try await cold.pendingPublications(in: resumed, history: records).isEmpty)
        #expect(await coldHTTP.writes == 0)
        #expect(await coldHTTP.count == 0)
    }

    @Test(arguments: [false, true])
    func uploadsOnePinnedLocalCopyAndIndependentlyChecksItsProviderIDAndDigest(replacingReceipt: Bool) async throws {
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let history = DropboxPublicationHistory(stateDirectory: fixture)
        let local = fixture.appendingPathComponent("Local.txt")
        let bytes = Data("A checked Dropbox note\n".utf8)
        try bytes.write(to: local, options: .withoutOverwriting)
        let selected = try await DropboxUploadSelection.observe(local, excluding: [], retaining: true)
        #expect(selected.byteCount == bytes.count)
        let asset = Self.readableFile(bytes: bytes.count)
            .replacingOccurrences(of: "Note.txt", with: "Uploaded.txt").replacingOccurrences(of: "/note.txt", with: "/uploaded.txt")
        let transport = Script(Self.connecting(allowingNewItems: true) + [
            .init(.list, Self.list([])),
            .init(.metadata, Self.missing, argument: ["path": "/Uploaded.txt"], status: 409),
            .init(.metadata, Self.missing, argument: ["path": "/Uploaded.txt"], status: 409),
            .init(.upload, Data(Self.withoutTag(asset).utf8), argument: ["path": "/Uploaded.txt"], uploading: bytes),
            .init(.metadata, Data(asset.utf8), argument: ["path": "id:note"]),
        ])
        let consent = try DropboxConsent.generated(allowingNewItems: true)
        let session = DropboxSession(http: .init { request, limit in
            let response = try await transport.send(request, limit: limit)
            if replacingReceipt, request.url == DropboxEndpoint.metadata.url, await transport.count == 2 {
                let directory = fixture.appendingPathComponent("dropbox-publication-records", isDirectory: true)
                let records = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                    .filter { $0.pathExtension == "json" }
                try #require(records.count == 1)
                let record = try #require(records.first)
                try Data(contentsOf: record).write(to: record, options: .atomic)
            }
            return response
        })
        let page = try await session.connect(consent.consent, callback: consent.callback)
        let result = try await session.uploadNewFile(selected, named: "Uploaded.txt", excluding: [], in: page, history: history)
        #expect(result == (replacingReceipt ? .refusedWithLocalRecord : .created))
        #expect(try Data(contentsOf: local) == bytes)
        #expect(try await session.pendingPublications(in: page, history: history).count == (replacingReceipt ? 1 : 0))
        #expect(await transport.writes == (replacingReceipt ? 0 : 1))
        #expect(await transport.count == (replacingReceipt ? 2 : 0))
    }

    enum StagedUploadCase: CaseIterable, Sendable { case verified, occupied, lostReply }

    @Test(arguments: StagedUploadCase.allCases)
    func streamsOneLargerDropboxUploadWithItsBlockHashAndColdReview(_ example: StagedUploadCase) async throws {
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let history = DropboxPublicationHistory(stateDirectory: fixture)
        let local = fixture.appendingPathComponent("Source.bin")
        let first = Data(repeating: 0x42, count: DropboxUploadSelection.maximumBytes)
        let end = Data("partial block".utf8)
        let bytes = first + end
        try bytes.write(to: local, options: .withoutOverwriting)
        await #expect(throws: DropboxFailure.responseLimit) {
            try await DropboxUploadSelection.observe(local, excluding: [], retaining: true)
        }
        let selected = try await DropboxUploadSelection.observe(local, excluding: [], retaining: true, allowsStagedFile: true)
        let digest = SHA256.hash(data: Data(SHA256.hash(data: first)) + Data(SHA256.hash(data: end)))
            .map { String(format: "%02x", $0) }.joined()
        let asset = """
            {".tag":"file","id":"id:large","name":"Large.bin","path_lower":"/large.bin","size":\(bytes.count),
             "rev":"0123456789abcdef","content_hash":"\(digest)"}
            """
        let destination = ["path": "/Large.bin"]
        let confirmed = Script.Step(.metadata, Data(asset.utf8), argument: destination)
        let response: (Int, Data) = switch example {
        case .verified: (200, Data(Self.withoutTag(asset).utf8))
        case .occupied: (409, Data(#"{"error":{".tag":"path","path":{".tag":"conflict"}}}"#.utf8))
        case .lostReply: (503, Data())
        }
        var steps = Self.connecting(allowingNewItems: true) + [
            Script.Step(.list, Self.list([])),
            .init(.metadata, Self.missing, argument: destination, status: 409),
            .init(.metadata, Self.missing, argument: destination, status: 409),
            .init(.upload, response.1, argument: ["path": "/Large.bin", "content_hash": digest],
                  status: response.0, uploading: bytes, staged: true)
        ]
        if example == .verified {
            steps += [.init(.metadata, Data(asset.utf8), argument: ["path": "id:large"]), confirmed]
        } else if example == .occupied { steps.append(confirmed) }
        let transport = Script(steps)
        let consent = try DropboxConsent.generated(allowingNewItems: true)
        let session = Self.session(transport)
        let page = try await session.connect(consent.consent, callback: consent.callback)
        let result = try await session.uploadNewFile(selected, named: "Large.bin", excluding: [], in: page, history: history)
        #expect(result == (example == .verified ? .created : example == .occupied ? .nameInUse : .needsReview))
        #expect(try Data(contentsOf: local) == bytes)
        #expect(await transport.writes == 1)
        #expect(await transport.count == 0)
        if example == .lostReply {
            let freshTransport = Script(Self.connecting + [.init(.list, Self.list([])), confirmed])
            let fresh = Self.session(freshTransport)
            let newConsent = try DropboxConsent.generated()
            let current = try await fresh.connect(newConsent.consent, callback: newConsent.callback)
            let record = try #require(try await fresh.pendingPublications(in: current, history: history).first)
            #expect(record.intent.isStagedUpload && record.intent.uploadedByteCount == bytes.count && record.intent.uploadedHash == digest)
            #expect(try await fresh.checkPublication(record, in: current, history: history) == .requestedShapeVisible)
            #expect(await freshTransport.writes == 0)
            #expect(await freshTransport.count == 0)
        } else { #expect(try await session.pendingPublications(in: page, history: history).isEmpty) }
    }

    enum DuplicateCondition: Sendable, CaseIterable { case verified, occupied, sharedAfterListing, changedAfterRead, unconfirmed }

    @Test(arguments: DuplicateCondition.allCases)
    func duplicateReadsTheExactRevisionAndUsesTheCreateOnlyWriter(_ condition: DuplicateCondition) async throws {
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let history = DropboxPublicationHistory(stateDirectory: fixture)
        let bytes = Data("A checked Dropbox note\n".utf8)
        let original = Self.readableFile(bytes: bytes.count), name = "Note Copy.txt"
        let copied = original.replacingOccurrences(of: "id:note", with: "id:copy")
            .replacingOccurrences(of: "Note.txt", with: name).replacingOccurrences(of: "/note.txt", with: "/note copy.txt")
        let absent = Script.Step(.metadata, Self.missing, argument: ["path": "/" + name], status: 409)
        let same = Self.checkedMetadata(original, at: "id:note")
        var steps = Self.connecting(allowingNewItems: true) + [.init(.list, Self.list([original]))]
        if condition == .occupied { steps += [.init(.metadata, Data(copied.utf8), argument: ["path": "/" + name])] }
        else if condition == .sharedAfterListing { steps += [absent, Self.checkedMetadata(original, at: "id:note", shared: true)] }
        else {
            steps += [absent, same, .init(.download, bytes, argument: ["path": "rev:0123456789abcdef"],
                downloadMetadata: Self.withoutTag(original)), same, absent]
            if condition == .changedAfterRead {
                let later = original.replacingOccurrences(of: "0123456789abcdef", with: Self.updatedRevision)
                steps.append(Self.checkedMetadata(later, at: "id:note"))
            } else {
                steps.append(same)
                let accepted = condition == .verified
                steps.append(.init(.upload, accepted ? Data(Self.withoutTag(copied).utf8) : Data(),
                    argument: ["path": "/" + name], status: accepted ? 200 : 503, uploading: bytes))
                if accepted {
                    steps += [.init(.metadata, Data(copied.utf8), argument: ["path": "id:copy"]),
                              .init(.metadata, Data(copied.utf8), argument: ["path": "/" + name]), same]
                }
            }
        }
        let script = Script(steps), session = Self.session(script)
        let consent = try DropboxConsent.generated(allowingNewItems: true)
        let page = try await session.connect(consent.consent, callback: consent.callback)
        let item = try #require(page.items.first)
        #expect(item.canDuplicate)
        switch condition {
        case .verified, .unconfirmed:
            let outcome: DropboxPublicationOutcome = condition == .verified ? .created : .needsReview
            #expect(try await session.duplicateFile(item, named: name, in: page, history: history) { true } == outcome)
        case .occupied:
            await #expect(throws: DropboxFailure.nameInUse) {
                try await session.duplicateFile(item, named: name, in: page, history: history) { true }
            }
        case .sharedAfterListing, .changedAfterRead:
            await #expect(throws: DropboxFailure.changed) {
                try await session.duplicateFile(item, named: name, in: page, history: history) { true }
            }
        }
        #expect(try await session.pendingPublications(in: page, history: history).count == (condition == .unconfirmed ? 1 : 0))
        #expect(await script.writes == (condition == .verified || condition == .unconfirmed ? 1 : 0))
        #expect(await script.count == 0)
    }

    enum GroupExpectation: Sendable, CaseIterable { case all, earlyConflict, lateConflict, interrupted, stopped }

    @MainActor @Test(arguments: GroupExpectation.allCases)
    func fileGroupChecksNamesAndReportsOnlyTheVerifiedPrefix(_ expected: GroupExpectation) async throws {
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let history = DropboxPublicationHistory(stateDirectory: fixture)
        let names = ["First.txt", "Second.txt"]
        let bytes = Data("A checked Dropbox note\n".utf8)
        let files = try await Self.selectedFiles(names, bytes: bytes, in: fixture)
        let first = Self.readableFile(bytes: bytes.count).replacingOccurrences(of: "Note.txt", with: names[0])
            .replacingOccurrences(of: "/note.txt", with: "/first.txt").replacingOccurrences(of: "id:note", with: "id:first")
        let second = first.replacingOccurrences(of: names[0], with: names[1])
            .replacingOccurrences(of: "/first.txt", with: "/second.txt").replacingOccurrences(of: "id:first", with: "id:second")
        func vacant(_ name: String) -> Script.Step {
            .init(.metadata, Self.missing, argument: ["path": "/" + name], status: 409)
        }
        var steps = Self.connecting(allowingNewItems: true) + [.init(.list, Self.list([])), vacant(names[0])]
        let secondExists = Script.Step(.metadata, Data(second.utf8), argument: ["path": "/" + names[1]])
        steps.append(expected == .earlyConflict ? secondExists : vacant(names[1]))
        if expected != .earlyConflict {
            steps += [vacant(names[0]), vacant(names[0]),
                .init(.upload, Data(Self.withoutTag(first).utf8), argument: ["path": "/" + names[0]], uploading: bytes),
                .init(.metadata, Data(first.utf8), argument: ["path": "id:first"])]
            switch expected {
            case .all, .interrupted:
                steps += [vacant(names[1]), vacant(names[1]),
                    .init(.upload, expected == .all ? Data(Self.withoutTag(second).utf8) : Data(),
                        argument: ["path": "/" + names[1]], status: expected == .all ? 200 : 503, uploading: bytes)]
                if expected == .all { steps.append(.init(.metadata, Data(second.utf8), argument: ["path": "id:second"])) }
            case .lateConflict: steps.append(secondExists)
            case .earlyConflict, .stopped: break
            }
        }
        let transport = Script(steps)
        let consent = try DropboxConsent.generated(allowingNewItems: true)
        let session = Self.session(transport)
        let page = try await session.connect(consent.consent, callback: consent.callback)
        var progress = [Int]()
        let report = try await session.uploadNewFiles(files, excluding: [], in: page, history: history, confirming: { true }) { completed, total in
            #expect(total == 2)
            progress.append(completed)
            if expected == .stopped && completed == 1 { withUnsafeCurrentTask { $0?.cancel() } }
        }
        #expect(report.total == 2 && report.verified == (expected == .all ? 2 : expected == .earlyConflict ? 0 : 1))
        #expect(progress == (expected == .earlyConflict ? [] : [0, 1]))
        let receipt = try await session.pendingPublications(in: page, history: history)
        switch (expected, report.stop) {
        case (.all, nil), (.stopped, .cancelled): break
        case (.earlyConflict, .refused(let name, _)), (.lateConflict, .refused(let name, _)),
             (.interrupted, .unconfirmed(let name)): #expect(name == names[1])
        default: Issue.record("Unexpected grouped-upload settlement.")
        }
        #expect(await transport.count == 0 && receipt.count == (expected == .interrupted ? 1 : 0))
        for name in names { #expect(try Data(contentsOf: fixture.appendingPathComponent(name)) == bytes) }
    }

    private static func selectedFiles(_ names: [String], bytes: Data, in folder: URL) async throws -> [DropboxUploadSelection] {
        var selected = [DropboxUploadSelection]()
        for name in names {
            let file = folder.appendingPathComponent(name)
            try bytes.write(to: file, options: .withoutOverwriting)
            selected.append(try await DropboxUploadSelection.observe(file, excluding: [], retaining: true))
        }
        return selected
    }

    @Test func replacedOrCloudLocalSourceCannotReachDropboxUpload() async throws {
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let history = DropboxPublicationHistory(stateDirectory: fixture)
        let local = fixture.appendingPathComponent("Local.txt")
        let bytes = Data("A checked Dropbox note\n".utf8)
        try bytes.write(to: local, options: .withoutOverwriting)
        await #expect(throws: DropboxFailure.localUploadUnavailable) {
            try await DropboxUploadSelection.observe(local, excluding: [fixture], retaining: true)
        }
        let selected = try await DropboxUploadSelection.observe(local, excluding: [], retaining: true)
        try bytes.write(to: local, options: .atomic)
        let transport = Script(Self.connecting(allowingNewItems: true) + [
            .init(.list, Self.list([])),
            .init(.metadata, Self.missing, status: 409),
        ])
        let consent = try DropboxConsent.generated(allowingNewItems: true)
        let session = Self.session(transport)
        let page = try await session.connect(consent.consent, callback: consent.callback)
        await #expect(throws: DropboxFailure.localUploadChanged) {
            try await session.uploadNewFile(selected, named: "Uploaded.txt", excluding: [], in: page, history: history)
        }
        #expect(try await session.pendingPublications(in: page, history: history).isEmpty)
        #expect(await transport.writes == 0)
        #expect(await transport.count == 0)
    }

    @Test func allowsQuarantinedLocalFileForDropboxUploadWhilePreservingLocalQuarantine() async throws {
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let local = fixture.appendingPathComponent("Downloaded.txt")
        let bytes = Data("A quarantined Dropbox upload\n".utf8)
        try bytes.write(to: local, options: .withoutOverwriting)
        let quarantine = "0081;6adfa9c1;sharingd;FB757FC2-E198-44DD-834F-F60F58E133FC"
        let status = quarantine.withCString { setxattr(local.path, "com.apple.quarantine", $0, strlen($0), 0, 0) }
        #expect(status == 0)
        let selected = try await DropboxUploadSelection.observe(local, excluding: [], retaining: true)
        try await selected.validate(excluding: [])
        #expect(try await selected.read(excluding: []) == bytes)
        #expect(getxattr(local.path, "com.apple.quarantine", nil, 0, 0, 0) > 0)
    }

    @Test func moveToDeletedFilesChecksTheRevisionAndKeepsUnconfirmedActivityWithoutRetry() async throws {
        #expect(DropboxEndpoint.trash.readableStatuses.contains(409))
        let directory = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = DropboxPublicationHistory(stateDirectory: directory)
        let row = Self.readableFile(bytes: 24)
        let writable = try DropboxConsent.generated(allowingNewItems: true)
        let checks = Self.updateMetadata(row)
        let submission = ["path": "id:note", "parent_rev": "0123456789abcdef"]
        let missing = ["id:note", "/Note.txt"].map {
            Script.Step(.metadata, Self.missing, argument: ["path": $0], status: 409, checksSharing: true)
        }
        let baseline = Self.connecting(allowingNewItems: true) + [.init(.list, Self.list([row]))] + checks

        let stopped = Script(baseline)
        let stopping = Self.session(stopped)
        let stoppedPage = try await stopping.connect(writable.consent, callback: writable.callback)
        let stoppedItem = try #require(stoppedPage.items.first)
        await #expect(throws: DropboxFailure.changed) {
            try await stopping.moveFileToDeletedFiles(stoppedItem, in: stoppedPage, history: history, confirming: { false })
        }
        #expect(await stopped.writes == 0)
        #expect(await stopped.count == 0)
        #expect(try await stopping.pendingPublications(in: stoppedPage, history: history).isEmpty)

        for status in [200, 409, 503] {
            let reply = switch status {
            case 200: Data("{\"metadata\":\(Self.withoutTag(row))}".utf8)
            case 409: Data(#"{"error":{".tag":"path_write","path_write":{".tag":"conflict"}}}"#.utf8)
            default: Data()
            }
            let script = Script(baseline + checks + [.init(.trash, reply, argument: submission, status: status)]
                + (status == 200 ? missing : []))
            let session = Self.session(script)
            let page = try await session.connect(writable.consent, callback: writable.callback)
            let item = try #require(page.items.first)
            let outcome = try await session.moveFileToDeletedFiles(item, in: page, history: history, confirming: { true })
            let expected: CloudFileTrashOutcome = switch status {
            case 200: .moved(localRecordRetained: false)
            case 409: .changed
            default: .needsReview
            }
            #expect(outcome == expected)
            #expect(try await session.pendingPublications(in: page, history: history).count == (status == 503 ? 1 : 0))
            #expect(await script.writes == 1)
            #expect(await script.count == 0)
        }

        let coldScript = Script(Self.connecting + [.init(.list, Self.list([]))] + missing)
        let cold = Self.session(coldScript)
        let readOnly = try DropboxConsent.generated()
        let page = try await cold.connect(readOnly.consent, callback: readOnly.callback)
        let records = try await cold.pendingPublications(in: page, history: history)
        let record = try #require(records.first)
        #expect(record.title.contains("Note.txt"))
        #expect(try await cold.checkPublication(record, in: page, history: history) == .trashSourceAbsent)
        #expect(await coldScript.writes == 0)
        #expect(await coldScript.count == 0)
    }

    @Test func personalDropboxDeletesRootAndNestedFilesWithoutNeedsReview() async throws {
        let directory = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = DropboxPublicationHistory(stateDirectory: directory)
        let rootRow = Self.readableFile(bytes: 24).replacingOccurrences(of: #""id":"id:note""#, with: #""id":"id:note","has_explicit_shared_members":false"#)
        let checks = [Script.Step(.metadata, Data(rootRow.utf8), argument: ["path": "/Note.txt"], checksSharing: true),
                      .init(.metadata, Data(rootRow.utf8), argument: ["path": "id:note"], checksSharing: true)]
        let missing = [Script.Step(.metadata, Data(#"{"error":{".tag":"path","path":{".tag":"not_found"}}}"#.utf8), argument: ["path": "id:note"], status: 409, checksSharing: true),
                       .init(.metadata, Data(#"{"error":{".tag":"path","path":{".tag":"not_found"}}}"#.utf8), argument: ["path": "/Note.txt"], status: 409, checksSharing: true)]
        let submission = ["path": "id:note", "parent_rev": "0123456789abcdef"]
        let writeScope = "account_info.read files.metadata.read files.content.read files.content.write"
        let tokenReply = Data(#"{"access_token":"generated-bearer","token_type":"bearer","expires_in":3600,"scope":"\#(writeScope)","account_id":"dbid:generated"}"#.utf8)
        let connectSteps: [Script.Step] = [.init(.token, tokenReply), .init(.account, Self.personalAccount())]
        let personalConsent = try DropboxConsent.generated(access: .personalDropbox, personalFileAccess: .personalFolders)
        let rootReply = Data("{\"metadata\":\(Self.withoutTag(rootRow))}".utf8)
        var rootSteps = connectSteps
        rootSteps.append(.init(.list, Self.list([rootRow])))
        rootSteps.append(contentsOf: checks)
        rootSteps.append(contentsOf: checks)
        rootSteps.append(.init(.trash, rootReply, argument: submission))
        rootSteps.append(contentsOf: missing)
        let rootScript = Script(rootSteps, personalRoot: "1842")
        let rootSession = Self.session(rootScript)
        let rootPage = try await rootSession.connect(personalConsent.consent, callback: personalConsent.callback)
        let rootItem = try #require(rootPage.items.first)
        let rootOutcome = try await rootSession.moveFileToDeletedFiles(rootItem, in: rootPage, history: history, confirming: { true })
        #expect(rootOutcome == .moved(localRecordRetained: false))
        #expect(try await rootSession.pendingPublications(in: rootPage, history: history).isEmpty)

        // Nested folder delete must validate metadata and absent state relative to the nested folder path.
        let folder = #"{".tag":"folder","id":"id:reports","name":"Reports","path_lower":"/reports"}"#
        let nestedRow = rootRow.replacingOccurrences(of: "/note.txt", with: "/reports/note.txt")
        let observeFolder = Script.Step(.metadata, Data(folder.utf8), argument: ["path": "id:reports"])
        let openFolder: [Script.Step] = [observeFolder, .init(.list, Self.list([nestedRow]), argument: ["path": "id:reports"]), observeFolder]
        let nestedChecks = [Script.Step(.metadata, Data(nestedRow.utf8), argument: ["path": "/reports/Note.txt"], checksSharing: true),
                            .init(.metadata, Data(nestedRow.utf8), argument: ["path": "id:note"], checksSharing: true)]
        let nestedMissing = [Script.Step(.metadata, Data(#"{"error":{".tag":"path","path":{".tag":"not_found"}}}"#.utf8), argument: ["path": "id:note"], status: 409, checksSharing: true),
                             .init(.metadata, Data(#"{"error":{".tag":"path","path":{".tag":"not_found"}}}"#.utf8), argument: ["path": "/reports/Note.txt"], status: 409, checksSharing: true)]
        let nestedReply = Data("{\"metadata\":\(Self.withoutTag(nestedRow))}".utf8)
        var nestedSteps = connectSteps
        nestedSteps.append(.init(.list, Self.list([folder])))
        nestedSteps.append(contentsOf: openFolder)
        nestedSteps.append(contentsOf: nestedChecks)
        nestedSteps.append(contentsOf: nestedChecks)
        nestedSteps.append(.init(.trash, nestedReply, argument: submission))
        nestedSteps.append(contentsOf: nestedMissing)
        let nestedScript = Script(nestedSteps, personalRoot: "1842")
        let nestedSession = Self.session(nestedScript)
        let top = try await nestedSession.connect(personalConsent.consent, callback: personalConsent.callback)
        let nestedPage = try await nestedSession.openFolder(try #require(top.items.first), from: top)
        let nestedItem = try #require(nestedPage.items.first)
        let nestedOutcome = try await nestedSession.moveFileToDeletedFiles(nestedItem, in: nestedPage, history: history, confirming: { true })
        #expect(nestedOutcome == .moved(localRecordRetained: false))
        #expect(try await nestedSession.pendingPublications(in: nestedPage, history: history).isEmpty)
    }

    @Test func filenameSearchIsScopedAndOpensOnlyACheckedContainingFolder() async throws {
        let folder = #"{".tag":"folder","id":"id:reports","name":"Reports","path_lower":"/reports"}"#
        let note = Self.readableFile(bytes: 24).replacingOccurrences(of: "/note.txt", with: "/reports/note.txt")
        let outside = note.replacingOccurrences(of: "/reports/", with: "/other/").replacingOccurrences(of: "id:note", with: "id:outside")
        let contentOnly = note.replacingOccurrences(of: "Note.txt", with: "Unrelated.txt")
            .replacingOccurrences(of: "/note.txt", with: "/unrelated.txt").replacingOccurrences(of: "id:note", with: "id:unrelated")
        func searchReply(_ rows: [String], cursor: String? = nil) -> Data {
            let matches = rows.map { #"{ "metadata": { ".tag": "metadata", "metadata": \#($0) } }"# }.joined(separator: ",")
            return Data("{\"matches\":[\(matches)],\"has_more\":\(cursor != nil)\(cursor.map { ",\"cursor\":\"\($0)\"" } ?? "")}".utf8)
        }
        let observeFolder = Script.Step(.metadata, Data(folder.utf8), argument: ["path": "id:reports"])
        let openFolder = [observeFolder, .init(.list, Self.list([note]), argument: ["path": "id:reports"]), observeFolder]
        let scope = Script.Step(.searchNames, searchReply([note, outside, contentOnly], cursor: "another-page"),
            argument: ["query": "Note"], searchScope: "id:reports")
        let script = Script(Self.connecting(allowingNewItems: true) + [.init(.list, Self.list([folder]))] + openFolder
            + [observeFolder, scope, .init(.continueSearch, searchReply([note]), argument: ["cursor": "another-page"]), observeFolder,
                observeFolder, .init(.metadata, Data(note.utf8), argument: ["path": "id:note"])] + openFolder)
        let session = Self.session(script)
        let consent = try DropboxConsent.generated(allowingNewItems: true)
        let root = try await session.connect(consent.consent, callback: consent.callback)
        let page = try await session.openFolder(try #require(root.items.first), from: root)
        let results = try await session.findNames(" Note ", in: page)
        let match = try #require(results.items.first)
        #expect(results.folder.nameSearch == "Note" && results.path.count == 3 && results.isIncomplete)
        #expect(results.items.count == 1 && match.name == "Note.txt" && match.containingPath == "/reports")
        #expect(!match.canReadText && !match.canBrowseVersions && !match.canDownload && !results.canCreateFiles)
        await #expect(throws: DropboxFailure.changed) { try await session.readText(match, in: results) }
        let opened = try await session.openContainingFolder(match, in: results)
        #expect(opened.page.folder == page.folder && opened.page.items.first?.id == opened.selectedID)
        #expect(opened.page.items.first?.canDownload == true)
        await #expect(throws: DropboxFailure.changed) { try await session.openContainingFolder(match, in: results) }
        #expect(await script.writes == 0)
        #expect(await script.count == 0)
    }

    @Test func providerLinksDoNotMintABodyRead() throws {
        let source = Self.readableFile(bytes: 12)
        let metadata = source.replacingOccurrences(of: "}", with: #","symlink_info":{"target":"generated-target"}}"#)
        let wire = try JSONDecoder().decode(DropboxEntry.Wire.self, from: Data(metadata.utf8))
        let listed = try #require(DropboxEntry(wire))
        #expect(!listed.canReadFile(upTo: 64))
    }

    @Test func corruptOrChangedDropboxRevisionDoesNotProduceATextSnapshot() async throws {
        let bytes = Data("A checked Dropbox note\n".utf8)
        let row = Self.readableFile(bytes: bytes.count)
        let metadata = Data(row.utf8)
        let auth = try DropboxConsent.generated()
        let corrupt = Script(Self.connecting + [
            .init(.list, Self.list([row])),
            .init(.metadata, metadata, argument: ["path": "id:note"]),
            .init(.download, Data(repeating: 65, count: bytes.count), argument: ["path": "rev:0123456789abcdef"],
                downloadMetadata: Self.withoutTag(row)),
        ])
        let first = Self.session(corrupt)
        let firstPage = try await first.connect(auth.consent, callback: auth.callback)
        let firstFile = try #require(firstPage.items.first)
        await #expect(throws: DropboxFailure.changed) { try await first.readText(firstFile, in: firstPage) }
        #expect(await corrupt.count == 0)
        let changed = Script(Self.connecting + [
            .init(.list, Self.list([row])),
            .init(.metadata, metadata),
            .init(.download, bytes, argument: ["path": "rev:0123456789abcdef"], downloadMetadata: Self.withoutTag(row)),
            .init(.metadata, Data(row.replacingOccurrences(of: "0123456789abcdef", with: "1234567890abcdef").utf8)),
        ])
        let second = Self.session(changed)
        let secondPage = try await second.connect(auth.consent, callback: auth.callback)
        let secondFile = try #require(secondPage.items.first)
        await #expect(throws: DropboxFailure.changed) { try await second.readText(secondFile, in: secondPage) }
        #expect(await changed.count == 0)
    }

    @Test func comparesOnlyTheBoundDropboxFileHistoryAndRefusesAChangedOlderRevision() async throws {
        let current = Data("A checked Dropbox note\n".utf8)
        let saved = Data("An older Dropbox note\n".utf8)
        let currentFile = Self.readableFile(bytes: current.count)
        let savedFile = try Self.updatedFile(saved).replacingOccurrences(of: "\"rev\":",
            with: "\"server_modified\":\"2026-11-24T10:00:00Z\",\"rev\":")
        let priorName = Self.renamedFile(savedFile).replacingOccurrences(of: Self.updatedRevision, with: "2123456789abcdef")
        func catalog(_ older: [String]) -> [Script.Step] {
            let rows = ([currentFile] + older).map(Self.withoutTag).joined(separator: ",")
            return [
                .init(.metadata, Data(currentFile.utf8), argument: ["path": "id:note"]),
                .init(.listRevisions, Data("{\"entries\":[\(rows)],\"is_deleted\":false,\"has_more\":false}".utf8),
                    argument: ["path": "id:note"]),
                .init(.metadata, Data(currentFile.utf8), argument: ["path": "id:note"]),
            ]
        }
        let earlier = catalog([savedFile, priorName])
        let readingSaved = Script.Step(.download, saved, argument: ["path": "rev:" + Self.updatedRevision],
            downloadMetadata: Self.withoutTag(savedFile))
        let listing = Script.Step(.list, Self.list([currentFile]))
        var steps = Self.connecting
        steps.append(listing)
        steps.append(contentsOf: earlier)
        steps.append(contentsOf: earlier)
        steps.append(readingSaved)
        steps.append(contentsOf: Self.readText(currentFile, bytes: current))
        steps.append(contentsOf: earlier)
        steps.append(contentsOf: earlier)
        steps.append(readingSaved)
        steps.append(contentsOf: catalog([priorName]))
        steps.append(listing)
        let script = Script(steps)
        let session = Self.session(script), auth = try DropboxConsent.generated()
        let page = try await session.connect(auth.consent, callback: auth.callback)
        let file = try #require(page.items.first)
        let history = try await session.versionHistory(for: file, in: page)
        let version = try #require(history.versions.first)
        #expect(history.fileName == "Note.txt" && history.canCompare && history.isIncomplete && history.versions.count == 1)
        #expect(version.canReadText && version.byteCount == Int64(saved.count))
        let pair = try await session.compareTextVersion(version.id, from: history, in: page)
        #expect(pair.left.encoded == saved && pair.right.encoded == current)
        await #expect(throws: DropboxFailure.changed) { try await session.readTextVersion(version.id, from: history, in: page) }
        let newerPage = try await session.list(page.folder)
        await #expect(throws: DropboxFailure.changed) { try await session.readTextVersion(version.id, from: history, in: newerPage) }
        #expect(await script.count == 0)
        #expect(await script.writes == 0)
    }

    enum EarlierDropboxRestore: CaseIterable, Sendable { case restored, stopped, retiredVersion, conflict, lostReply, readOnly }

    @Test(arguments: EarlierDropboxRestore.allCases)
    func restoresEarlierDropboxTextWithTheExactIDAndRevision(_ mode: EarlierDropboxRestore) async throws {
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let history = DropboxPublicationHistory(stateDirectory: fixture)
        let currentBytes = Data("A checked Dropbox note\n".utf8), earlierBytes = Data("The earlier Dropbox note\n".utf8)
        let current = Self.readableFile(bytes: currentBytes.count)
        let earlier = try Self.updatedFile(earlierBytes).replacingOccurrences(of: "\"rev\":",
            with: "\"server_modified\":\"2026-11-24T10:00:00Z\",\"rev\":")
        let restoredRevision = "2123456789abcdef"
        let restored = try Self.updatedFile(earlierBytes).replacingOccurrences(of: Self.updatedRevision, with: restoredRevision)
        let metadata = Script.Step(.metadata, Data(current.utf8), argument: ["path": "id:note"])
        func catalog(includesEarlier: Bool = true) -> [Script.Step] {
            let files = (includesEarlier ? [current, earlier] : [current]).map(Self.withoutTag).joined(separator: ",")
            let replies = "{\"entries\":[\(files)],\"is_deleted\":false,\"has_more\":false}"
            return [metadata, .init(.listRevisions, Data(replies.utf8), argument: ["path": "id:note"]), metadata]
        }
        let writable = mode != .readOnly
        var steps = Self.connecting(allowingNewItems: writable) + [.init(.list, Self.list([current]))] + catalog()
        if writable, mode != .stopped {
            steps += catalog()
            steps += [.init(.download, earlierBytes, argument: ["path": "rev:" + Self.updatedRevision], downloadMetadata: Self.withoutTag(earlier))]
            steps += Self.readText(current, bytes: currentBytes)
            steps += catalog(includesEarlier: mode != .retiredVersion)
            if mode != .retiredVersion {
                steps += Self.updateMetadata(current) + Self.updateMetadata(current)
                let conflict = #"{"error":{".tag":"path","path":{".tag":"conflict","conflict":{".tag":"file"}}}}"#
                let reply = switch mode {
                case .conflict: Self.updateSubmission(conflict, bytes: earlierBytes, status: 409)
                case .lostReply: Self.updateSubmission("", bytes: earlierBytes, status: 503)
                default: Self.updateSubmission(restored, bytes: earlierBytes)
                }
                steps.append(reply)
                if mode == .restored {
                    steps += Self.updateMetadata(restored)
                    steps += Self.readText(restored, bytes: earlierBytes, revision: restoredRevision)
                    steps += Self.updateMetadata(restored)
                }
            }
        }
        let wire = Script(steps), session = Self.session(wire)
        let consent = try DropboxConsent.generated(allowingNewItems: writable)
        let page = try await session.connect(consent.consent, callback: consent.callback)
        let row = try #require(page.items.first)
        #expect(page.canRestoreEarlierTextVersion(row) == writable)
        let versions = try await session.versionHistory(for: row, in: page)
        let selected = try #require(versions.versions.first)
        let restore = {
            try await session.restoreEarlierTextVersion(selected.id, from: versions, in: page, history: history) { mode != .stopped }
        }
        switch mode {
        case .stopped, .retiredVersion:
            await #expect(throws: DropboxFailure.changed) { try await restore() }
        case .readOnly:
            await #expect(throws: DropboxFailure.newItemsUnavailable) { try await restore() }
        case .restored:
            guard case .saved(let binding, localRecordRetained: false) = try await restore() else {
                Issue.record("The selected historical text was not verified in the restored revision")
                return
            }
            #expect(binding.original.revision == restoredRevision && binding.original.fileID == "id:note")
        case .conflict:
            guard case .conflict = try await restore() else { Issue.record("The late conflict did not cleanly refuse"); return }
        case .lostReply:
            guard case .needsReview = try await restore() else { Issue.record("The missing response needed review"); return }
        }
        #expect(await wire.count == 0)
        #expect(await wire.writes == ([.restored, .conflict, .lostReply].contains(mode) ? 1 : 0))
        let records = try await session.pendingPublications(in: page, history: history)
        if mode == .lostReply {
            let record = try #require(records.first)
            let coldWire = Script(Self.connecting + [.init(.list, Self.list([restored]))] + Self.updateMetadata(restored))
            let cold = Self.session(coldWire), readOnly = try DropboxConsent.generated()
            let reopened = try await cold.connect(readOnly.consent, callback: readOnly.callback)
            #expect(try await cold.checkPublication(record, in: reopened, history: history) == .updatedRevisionVisible)
            #expect(await coldWire.count == 0)
            #expect(await coldWire.writes == 0)
        } else { #expect(records.isEmpty) }
    }

    enum StoredVersionRestore: CaseIterable, Sendable { case restored, unchanged, retired, conflict, lostResponse, readOnly }

    @Test(arguments: StoredVersionRestore.allCases)
    func restoresStoredDropboxVersionsWithTheCurrentRevisionCondition(_ mode: StoredVersionRestore) async throws {
        let state = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: state) }
        let history = DropboxPublicationHistory(stateDirectory: state)
        let before = Data(repeating: 0xFF, count: 85 << 10)
        let saved = mode == .unchanged ? before : Data(repeating: 0x83, count: 86 << 10)
        let originalRev = "0123456789abcdef", restoredRev = "2123456789abcdef"
        let original = try Self.updatedFile(before).replacingOccurrences(of: Self.updatedRevision, with: originalRev)
        let earlier = try Self.updatedFile(saved).replacingOccurrences(of: "\"rev\":",
            with: "\"server_modified\":\"2026-11-24T10:00:00Z\",\"rev\":")
        let restored = try Self.updatedFile(saved).replacingOccurrences(of: Self.updatedRevision, with: restoredRev)
        let observed = Script.Step(.metadata, Data(original.utf8), argument: ["path": "id:note"])
        func catalog(includeEarlier: Bool = true) -> [Script.Step] {
            let entries = (includeEarlier ? [original, earlier] : [original]).map(Self.withoutTag).joined(separator: ",")
            return [observed, .init(.listRevisions, Data("{\"entries\":[\(entries)],\"is_deleted\":false,\"has_more\":false}".utf8),
                argument: ["path": "id:note"]), observed]
        }
        let writable = mode != .readOnly
        var steps = Self.connecting(allowingNewItems: writable) + [.init(.list, Self.list([original]))] + catalog()
        if writable {
            steps += catalog() + [.init(.download, saved, argument: ["path": "rev:" + Self.updatedRevision],
                downloadMetadata: Self.withoutTag(earlier))] + catalog() + Self.updateMetadata(original)
            if mode != .unchanged {
                steps += Self.updateMetadata(original) + catalog(includeEarlier: mode != .retired)
                switch mode {
                case .conflict:
                    let conflict = #"{"error":{".tag":"path","path":{".tag":"conflict","conflict":{".tag":"file"}}}}"#
                    steps.append(Self.updateSubmission(conflict, bytes: saved, status: 409))
                case .lostResponse: steps.append(Self.updateSubmission("", bytes: saved, status: 503))
                case .restored:
                    steps += [Self.updateSubmission(restored, bytes: saved)] + Self.updateMetadata(restored)
                        + Self.readText(restored, bytes: saved, revision: restoredRev) + Self.updateMetadata(restored)
                default: break
                }
            }
        }
        let wire = Script(steps), session = Self.session(wire)
        let auth = try DropboxConsent.generated(allowingNewItems: writable)
        let page = try await session.connect(auth.consent, callback: auth.callback)
        let row = try #require(page.items.first)
        #expect(!row.canReadText && !page.canRestoreEarlierTextVersion(row))
        #expect(page.canRestoreEarlierVersion(row) == writable)
        let versions = try await session.versionHistory(for: row, in: page)
        let selected = try #require(versions.versions.first)
        #expect(!selected.canReadText && selected.canRestore)
        let restore = { try await session.restoreEarlierVersion(selected.id, from: versions, in: page, history: history) }
        switch mode {
        case .readOnly: await #expect(throws: DropboxFailure.newItemsUnavailable) { try await restore() }
        case .retired: await #expect(throws: DropboxFailure.changed) { try await restore() }
        case .restored:
            guard case .restored(localRecordRetained: false) = try await restore() else {
                Issue.record("The binary version was not verified")
                return
            }
        case .unchanged:
            guard case .unchanged = try await restore() else { Issue.record("Identical data was not recognized"); return }
        case .conflict:
            guard case .conflict = try await restore() else { Issue.record("A late conflict did not refuse"); return }
        case .lostResponse:
            guard case .needsReview = try await restore() else { Issue.record("No private review was retained"); return }
        }
        #expect(await wire.count == 0)
        #expect(await wire.writes == ([.restored, .conflict, .lostResponse].contains(mode) ? 1 : 0))
        let records = try await session.pendingPublications(in: page, history: history)
        if mode == .lostResponse {
            let record = try #require(records.first)
            #expect(records.count == 1 && record.title == "Restore Earlier Version · Note.txt")
            let coldWire = Script(Self.connecting + [.init(.list, Self.list([restored]))] + Self.updateMetadata(restored))
            let cold = Self.session(coldWire), readOnly = try DropboxConsent.generated()
            let reopened = try await cold.connect(readOnly.consent, callback: readOnly.callback)
            #expect(try await cold.checkPublication(record, in: reopened, history: history) == .updatedRevisionVisible)
            #expect(await coldWire.count == 0)
            #expect(await coldWire.writes == 0)
        } else { #expect(records.isEmpty) }
    }

    enum PersonalEarlierRestore: CaseIterable, Sendable {
        case browseOnly, unsupportedEncoding, cancelled, verified, conflict, uncertain
    }

    @Test(arguments: PersonalEarlierRestore.allCases)
    func personalDropboxRestoresOnlyCheckedUTF8Revisions(_ mode: PersonalEarlierRestore) async throws {
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let history = DropboxPublicationHistory(stateDirectory: fixture)
        let currentBytes = Data("A checked Dropbox note\n".utf8)
        let earlierBytes = mode == .unsupportedEncoding
            ? Data([0xff, 0xfe, 0x41, 0x00]) : Data("An earlier Dropbox note\n".utf8)
        let current = Self.readableFile(bytes: currentBytes.count)
        let earlier = try Self.updatedFile(earlierBytes).replacingOccurrences(of: "\"rev\":",
            with: "\"server_modified\":\"2026-11-24T10:00:00Z\",\"rev\":")
        let restoredRev = "2123456789abcdef"
        let restored = earlier.replacingOccurrences(of: Self.updatedRevision, with: restoredRev)
        let metadata = Script.Step(.metadata, Data(current.utf8), argument: ["path": "id:note"])
        let rows = [current, earlier].map(Self.withoutTag).joined(separator: ",")
        let catalog: [Script.Step] = [metadata,
            .init(.listRevisions, Data(#"{"entries":[\#(rows)],"is_deleted":false,"has_more":false}"#.utf8),
                argument: ["path": "id:note"]), metadata]
        let writing = mode != .browseOnly
        let readScopes = "account_info.read files.metadata.read files.content.read"
        let scopes = writing ? readScopes + " files.content.write" : readScopes
        var steps: [Script.Step] = [.init(.token, Self.token(scope: scopes)), .init(.account, Self.personalAccount()),
            .init(.list, Self.list([current]), argument: ["path": ""])]
        steps += catalog
        if writing, mode != .cancelled {
            steps += catalog + [.init(.download, earlierBytes, argument: ["path": "rev:" + Self.updatedRevision],
                downloadMetadata: Self.withoutTag(earlier))]
            steps += Self.readText(current, bytes: currentBytes) + catalog
            if mode != .unsupportedEncoding {
                steps += Self.updateMetadata(current) + catalog + Self.updateMetadata(current)
                switch mode {
                case .verified:
                    steps += [Self.updateSubmission(restored, bytes: earlierBytes)] + Self.updateMetadata(restored)
                        + Self.readText(restored, bytes: earlierBytes, revision: restoredRev) + Self.updateMetadata(restored)
                case .conflict:
                    let conflict = #"{"error":{".tag":"path","path":{".tag":"conflict","conflict":{".tag":"file"}}}}"#
                    steps.append(Self.updateSubmission(conflict, bytes: earlierBytes, status: 409))
                case .uncertain:
                    steps.append(Self.updateSubmission("", bytes: earlierBytes, status: 503))
                default: break
                }
            }
        }
        let wire = Script(steps, personalRoot: "1842"), session = Self.session(wire)
        let auth = try DropboxConsent.generated(access: .personalDropbox, allowingPersonalTextUpdates: writing)
        let page = try await session.connect(auth.consent, callback: auth.callback)
        let item = try #require(page.items.first)
        #expect(page.canRestoreEarlierVersion(item) == writing && !page.canCreateFiles)
        let versions = try await session.versionHistory(for: item, in: page)
        let version = try #require(versions.versions.first)
        let restore = {
            try await session.restoreEarlierVersion(version.id, from: versions, in: page, history: history) { mode != .cancelled }
        }
        switch mode {
        case .browseOnly: await #expect(throws: DropboxFailure.newItemsUnavailable) { try await restore() }
        case .unsupportedEncoding: await #expect(throws: DropboxFailure.unsupportedText) { try await restore() }
        case .cancelled: await #expect(throws: DropboxFailure.changed) { try await restore() }
        case .verified:
            guard case .restored(localRecordRetained: false) = try await restore() else {
                Issue.record("Expected one verified conditional text revision")
                return
            }
        case .conflict:
            guard case .conflict = try await restore() else { Issue.record("Expected a no-change conflict"); return }
        case .uncertain:
            guard case .needsReview = try await restore() else { Issue.record("Expected an unresolved revision"); return }
        }
        let records = try await session.pendingPublications(in: page, history: history)
        if mode == .uncertain {
            let record = try #require(records.first)
            #expect(records.count == 1 && record.intent.version == 18 && record.intent.update?.personalVersionRestore == true
                && record.title == "Restore Earlier Version · Note.txt")
            let coldWire = Script([.init(.token, Self.token(scope: readScopes)), .init(.account, Self.personalAccount()),
                .init(.list, Self.list([restored]), argument: ["path": ""])] + Self.updateMetadata(restored), personalRoot: "1842")
            let cold = Self.session(coldWire), readOnly = try DropboxConsent.generated(access: .personalDropbox)
            let reopened = try await cold.connect(readOnly.consent, callback: readOnly.callback)
            #expect(try await cold.checkPublication(record, in: reopened, history: history) == .updatedRevisionVisible)
            let (remainingReads, submittedWrites) = await (coldWire.count, coldWire.writes)
            #expect(remainingReads == 0 && submittedWrites == 0)
        } else { #expect(records.isEmpty) }
        #expect(await wire.count == 0)
        #expect(await wire.writes == ([.verified, .conflict, .uncertain].contains(mode) ? 1 : 0))
    }

    enum EarlierDropboxCopy: CaseIterable, Sendable { case copied, occupied, stopped, shared, changed, unsettled, readOnly }

    @Test(arguments: EarlierDropboxCopy.allCases)
    func copiesACheckedEarlierDropboxRevisionUsingTheCreateOnlyWriter(_ mode: EarlierDropboxCopy) async throws {
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let history = DropboxPublicationHistory(stateDirectory: fixture)
        let bytes = Data("An older Dropbox note\n".utf8), name = "Earlier.txt", path = "/" + name
        let live = Self.readableFile(bytes: 23)
        let prior = try Self.updatedFile(bytes).replacingOccurrences(of: "\"rev\":",
            with: "\"server_modified\":\"2026-11-24T10:00:00Z\",\"rev\":")
        let copied = prior.replacingOccurrences(of: "id:note", with: "id:earlier-copy")
            .replacingOccurrences(of: "Note.txt", with: name).replacingOccurrences(of: "/note.txt", with: "/earlier.txt")
        let metadata = Script.Step(.metadata, Data(live.utf8), argument: ["path": "id:note"])
        let unshared = Self.checkedMetadata(live, at: "id:note")
        let vacant = Script.Step(.metadata, Self.missing, argument: ["path": path], status: 409)
        let output = Script.Step(.metadata, Data(copied.utf8), argument: ["path": path])
        func catalog(includingPrior: Bool = true) -> [Script.Step] {
            let rows = (includingPrior ? [live, prior] : [live]).map(Self.withoutTag).joined(separator: ",")
            return [metadata, .init(.listRevisions, Data("{\"entries\":[\(rows)],\"is_deleted\":false,\"has_more\":false}".utf8),
                argument: ["path": "id:note"]), metadata]
        }
        let writable = mode != .readOnly
        var steps = Self.connecting(allowingNewItems: writable) + [.init(.list, Self.list([live]))] + catalog()
        if mode == .occupied { steps.append(output) }
        else if writable {
            steps.append(vacant)
            if mode != .stopped {
                steps += catalog()
                steps.append(mode == .shared ? Self.checkedMetadata(live, at: "id:note", shared: true) : unshared)
                if mode != .shared {
                    steps += [.init(.download, bytes, argument: ["path": "rev:" + Self.updatedRevision],
                        downloadMetadata: Self.withoutTag(prior)), vacant] + catalog(includingPrior: mode != .changed)
                    if mode != .changed {
                        steps.append(unshared)
                        let accepted = mode == .copied
                        steps.append(.init(.upload, accepted ? Data(Self.withoutTag(copied).utf8) : Data(),
                            argument: ["path": path], status: accepted ? 200 : 503, uploading: bytes))
                        if accepted {
                            steps += [.init(.metadata, Data(copied.utf8), argument: ["path": "id:earlier-copy"]), output, unshared]
                        }
                    }
                }
            }
        }
        let transport = Script(steps), session = Self.session(transport)
        let consent = try DropboxConsent.generated(allowingNewItems: writable)
        let page = try await session.connect(consent.consent, callback: consent.callback)
        let versions = try await session.versionHistory(for: try #require(page.items.first), in: page)
        let priorRow = try #require(versions.versions.first)
        #expect(priorRow.canCopyToNewFile)
        let submitted = mode == .copied || mode == .unsettled
        if submitted {
            let outcome = try await session.copyEarlierVersion(priorRow.id, from: versions, named: name, in: page, history: history) { true }
            #expect(outcome == (mode == .copied ? .created : .needsReview))
        } else {
            let failure: DropboxFailure = mode == .occupied ? .nameInUse : mode == .readOnly ? .newItemsUnavailable : .changed
            await #expect(throws: failure) {
                try await session.copyEarlierVersion(priorRow.id, from: versions, named: name, in: page, history: history) { mode != .stopped }
            }
        }
        #expect(await transport.writes == (submitted ? 1 : 0))
        #expect(await transport.count == 0)
        #expect(try await session.pendingPublications(in: page, history: history).count == (mode == .unsettled ? 1 : 0))
        if mode == .unsettled {
            await session.disconnect()
            let coldWire = Script(Self.connecting + [.init(.list, Self.list([live, copied])), output])
            let cold = Self.session(coldWire), readOnly = try DropboxConsent.generated()
            let reopened = try await cold.connect(readOnly.consent, callback: readOnly.callback)
            let record = try #require(try await cold.pendingPublications(in: reopened, history: history).first)
            #expect(try await cold.checkPublication(record, in: reopened, history: history) == .requestedShapeVisible)
            #expect(await coldWire.count == 0)
            #expect(await coldWire.writes == 0)
        }
    }

    enum EarlierDownload: CaseIterable, Sendable { case buffered, staged, removedAfterRead }

    @Test(arguments: EarlierDownload.allCases)
    func downloadsAnEarlierBinaryVersionOnlyToTheCheckedLocalName(_ mode: EarlierDownload) async throws {
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let journal = fixture.appendingPathComponent("history")
        let engine = RecoverableFileOperations(journalDirectory: journal, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let staged = mode != .buffered
        let bytes = Data(repeating: 0xff, count: (staged ? DropboxSession.maximumDownloadBytes : DropboxSession.maximumTextBytes) + 256)
        let state = fixture.appendingPathComponent("State", isDirectory: true)
        if staged { try await PrivateStateDirectory(directory: state).prepare() }
        let live = Self.readableFile(bytes: 23)
        let older = try Self.updatedFile(bytes).replacingOccurrences(of: "\"rev\":",
            with: "\"server_modified\":\"2026-11-24T10:00:00Z\",\"rev\":")
        let metadata = Script.Step(.metadata, Data(live.utf8), argument: ["path": "id:note"])
        func catalog(includingPrior: Bool = true) -> [Script.Step] {
            let entries = (includingPrior ? [live, older] : [live]).map(Self.withoutTag).joined(separator: ",")
            return [metadata, .init(.listRevisions,
                Data("{\"entries\":[\(entries)],\"is_deleted\":false,\"has_more\":false}".utf8),
                argument: ["path": "id:note"]), metadata]
        }
        let media = Script.Step(.download, bytes, argument: ["path": "rev:" + Self.updatedRevision],
            downloadMetadata: Self.withoutTag(older))
        let script = Script(Self.connecting + [.init(.list, Self.list([live]))] + catalog() + catalog()
            + [media] + catalog(includingPrior: mode != .removedAfterRead))
        let session = Self.session(script), auth = try DropboxConsent.generated()
        let page = try await session.connect(auth.consent, callback: auth.callback)
        let history = try await session.versionHistory(for: try #require(page.items.first), in: page)
        let version = try #require(history.versions.first)
        #expect(version.canDownload && !version.canReadText && version.byteCount == Int64(bytes.count))
        #expect(version.requiresDownloadStaging == staged)
        let output = fixture.appendingPathComponent("Saved bytes")
        let original = Data("existing generated file".utf8)
        try original.write(to: output, options: .withoutOverwriting)
        if staged {
            await #expect(throws: DropboxFailure.downloadStagingUnavailable) {
                try await session.prepareVersionDownload(version.id, from: history, in: page, to: output,
                    using: engine, chosenCloudRoots: [], retaining: true)
            }
        }
        await #expect(throws: FileOperationFailure.conflict) {
            try await session.prepareVersionDownload(version.id, from: history, in: page, to: output,
                using: engine, chosenCloudRoots: [], retaining: true, stagingIn: staged ? state : nil)
        }
        let vacant = fixture.appendingPathComponent("Earlier version")
        await #expect(throws: FileOperationFailure.sourceChanged) {
            try await session.prepareVersionDownload(version.id, from: history, in: page, to: vacant,
                using: engine, chosenCloudRoots: [], retaining: true, stagingIn: staged ? state : nil, confirming: { false })
        }
        #expect(await script.count == 7)
        let prepare = {
            try await session.prepareVersionDownload(version.id, from: history, in: page, to: vacant, using: engine,
                chosenCloudRoots: [], retaining: true, stagingIn: staged ? state : nil,
                receivedBytes: { received, total in #expect(staged && total == bytes.count && (1...total).contains(received)) })
        }
        if mode == .removedAfterRead {
            await #expect(throws: DropboxFailure.changed) { try await prepare() }
        } else {
            let plan = try await prepare()
            #expect(!FileManager.default.fileExists(atPath: vacant.path))
            let result = await engine.performReceivedFile(plan)
            #expect(result.result.disposition == .succeeded)
            #expect(try Data(contentsOf: vacant) == bytes)
            #expect(try vacant.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false)
            let cold = RecoverableFileOperations(journalDirectory: journal, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
            let undo = await cold.undo(recordID: try #require(result.recordID))
            #expect(undo.result.disposition == .succeeded)
        }
        #expect(!FileManager.default.fileExists(atPath: vacant.path))
        #expect(!FileManager.default.fileExists(atPath: state.appendingPathComponent("dropbox-download-staging/.receiving").path))
        #expect(try Data(contentsOf: output) == original)
        #expect(await script.count == 0)
        #expect(await script.writes == 0)
    }

    @Test func rejectsDeletedOrForeignDropboxRevisionCatalogsBeforeAnyBodyRequest() async throws {
        let file = Self.readableFile(bytes: 5)
        let alt = file.replacingOccurrences(of: "id:note", with: "id:other")
            .replacingOccurrences(of: "0123456789abcdef", with: Self.updatedRevision)
        for (deleted, rows) in [(true, [file]), (false, [file, alt])] {
            let contents = rows.map(Self.withoutTag).joined(separator: ",")
            let history = Data("{\"entries\":[\(contents)],\"is_deleted\":\(deleted),\"has_more\":false}".utf8)
            let script = Script(Self.connecting + [.init(.list, Self.list([file])), .init(.metadata, Data(file.utf8)),
                .init(.listRevisions, history, argument: ["path": "id:note"])])
            let session = Self.session(script), auth = try DropboxConsent.generated()
            let page = try await session.connect(auth.consent, callback: auth.callback)
            let selected = try #require(page.items.first)
            await #expect(throws: DropboxFailure.changed) { try await session.versionHistory(for: selected, in: page) }
            #expect(await script.count == 0)
            #expect(await script.writes == 0)
        }
    }

    enum RemovedDropboxEntry: CaseIterable, Sendable { case verified, moved, replacedBeforeBody, replacedAfterBody }

    @Test(arguments: RemovedDropboxEntry.allCases)
    func removedDropboxNamesRequireARealDeletionAndCheckedEarlierCopy(_ mode: RemovedDropboxEntry) async throws {
        let note = #"{".tag":"deleted","name":"Note.txt","path_lower":"/note.txt"}"#
        let duplicate = #"{".tag":"deleted","name":"Occupied.txt","path_lower":"/occupied.txt"}"#
        let liveDuplicate = #"{".tag":"file","name":"Occupied.txt","path_lower":"/occupied.txt","id":"id:current"}"#
        let outside = #"{".tag":"deleted","name":"Other.txt","path_lower":"/child/other.txt"}"#
        let bytes = Data("A checked Dropbox note\n".utf8)
        let earlier = Self.readableFile(bytes: bytes.count).replacingOccurrences(of: "\"rev\":",
            with: "\"server_modified\":\"2026-11-23T10:00:00Z\",\"rev\":")
        let deletionTime = mode == .moved ? "" : ",\"server_deleted\":\"2026-11-24T10:00:00Z\""
        let versions = Data("{\"is_deleted\":true,\"entries\":[\(Self.withoutTag(earlier))]\(deletionTime)}".utf8)
        let oldName = Script.Step(.metadata, Data(note.utf8), argument: ["path": "/note.txt"], checksDeletedEntry: true)
        let liveName = Script.Step(.metadata, Data(earlier.utf8), argument: ["path": "/note.txt"], checksDeletedEntry: true)
        let revision = Script.Step(.listRevisions, versions, argument: ["path": "/note.txt"], checksDeletedEntry: true)
        let prior = [oldName, revision, oldName]
        var steps = Self.connecting + [
            .init(.list, Self.list([])),
            .init(.list, Self.list([note, duplicate, outside], cursor: "next-removed", more: true),
                argument: ["path": ""], checksDeletedEntry: true),
            .init(.continueList, Self.list([liveDuplicate]), argument: ["cursor": "next-removed"]),
        ]
        if mode == .moved { steps += [oldName, revision] }
        else {
            steps += prior
            if mode == .replacedBeforeBody { steps += [liveName] }
            else {
                steps += prior + [.init(.download, bytes, argument: ["path": "rev:0123456789abcdef"], downloadMetadata: Self.withoutTag(earlier))]
                steps += mode == .verified ? prior + [.init(.list, Self.list([]))] : [liveName]
            }
        }
        let wire = Script(steps)
        let session = Self.session(wire), auth = try DropboxConsent.generated()
        let page = try await session.connect(auth.consent, callback: auth.callback)
        let report = try await session.deletedEntries(in: page)
        #expect(report.isIncomplete && report.items.map(\.name) == ["Note.txt"])
        #expect(await wire.downloads == 0)
        let item = try #require(report.items.first)
        if mode == .moved {
            await #expect(throws: DropboxFailure.deletedVersionUnavailable) {
                try await session.inspectDeletedEntry(item.id, from: report, in: page)
            }
            #expect(await wire.downloads == 0)
        } else {
            let version = try await session.inspectDeletedEntry(item.id, from: report, in: page)
            #expect(version.name == "Note.txt" && version.byteCount == Int64(bytes.count))
            let fixture = try LocalStorageTestFixtures.directory()
            defer { try? FileManager.default.removeItem(at: fixture) }
            let history = fixture.appendingPathComponent("history")
            let engine = RecoverableFileOperations(journalDirectory: history, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
            let occupant = fixture.appendingPathComponent("Occupied.txt")
            try Data("keep".utf8).write(to: occupant, options: .withoutOverwriting)
            await #expect(throws: FileOperationFailure.conflict) {
                try await session.prepareDeletedVersionDownload(version, in: page, to: occupant,
                    using: engine, chosenCloudRoots: [], retaining: true)
            }
            #expect(await wire.downloads == 0)
            let output = fixture.appendingPathComponent("Earlier copy.txt")
            if mode == .verified {
                let plan = try await session.prepareDeletedVersionDownload(version, in: page, to: output,
                    using: engine, chosenCloudRoots: [], retaining: true)
                let copied = await engine.performReceivedFile(plan)
                #expect(copied.result.disposition == .succeeded)
                #expect(try Data(contentsOf: output) == bytes)
                #expect(try output.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil)
                let cold = RecoverableFileOperations(journalDirectory: history, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
                #expect(await cold.undo(recordID: try #require(copied.recordID)).result.disposition == .succeeded)
                let new = try await session.list(page.folder)
                await #expect(throws: DropboxFailure.changed) {
                    try await session.prepareDeletedVersionDownload(version, in: new, to: output,
                        using: engine, chosenCloudRoots: [], retaining: true)
                }
            } else {
                await #expect(throws: DropboxFailure.changed) {
                    try await session.prepareDeletedVersionDownload(version, in: page, to: output,
                        using: engine, chosenCloudRoots: [], retaining: true)
                }
            }
            #expect(!FileManager.default.fileExists(atPath: output.path))
            #expect(try String(contentsOf: occupant, encoding: .utf8) == "keep")
            #expect(await wire.downloads == (mode == .replacedBeforeBody ? 0 : 1))
        }
        #expect(await wire.count == 0)
        #expect(await wire.writes == 0)
    }

    enum RemovedDropboxCopy: CaseIterable, Sendable { case verified, occupied, changedAfterRead, unconfirmed, usedOriginalID }

    @Test(arguments: RemovedDropboxCopy.allCases)
    func removedDropboxVersionCreatesOnlyANewCopy(_ mode: RemovedDropboxCopy) async throws {
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let history = DropboxPublicationHistory(stateDirectory: fixture)
        let bytes = Data("A checked Dropbox note\n".utf8)
        let name = "Recovered Note.txt"
        let tombstone = #"{".tag":"deleted","name":"Note.txt","path_lower":"/note.txt"}"#
        let earlier = Self.readableFile(bytes: bytes.count).replacingOccurrences(of: "\"rev\":",
            with: "\"server_modified\":\"2026-11-23T10:00:00Z\",\"rev\":")
        let deletion = Data("{\"is_deleted\":true,\"server_deleted\":\"2026-11-24T10:00:00Z\",\"entries\":[\(Self.withoutTag(earlier))]}".utf8)
        let deleted = Script.Step(.metadata, Data(tombstone.utf8), argument: ["path": "/note.txt"], checksDeletedEntry: true)
        let revision = Script.Step(.listRevisions, deletion, argument: ["path": "/note.txt"], checksDeletedEntry: true)
        let sameDeletion = [deleted, revision, deleted]
        let originalReappeared = Script.Step(.metadata, Data(earlier.utf8), argument: ["path": "/note.txt"], checksDeletedEntry: true)
        let recovered = earlier.replacingOccurrences(of: "id:note", with: mode == .usedOriginalID ? "id:note" : "id:recovered")
            .replacingOccurrences(of: "Note.txt", with: name).replacingOccurrences(of: "/note.txt", with: "/recovered note.txt")
        let vacant = Script.Step(.metadata, Self.missing, argument: ["path": "/" + name], status: 409)
        let atDestination = Script.Step(.metadata, Data(recovered.utf8), argument: ["path": "/" + name])
        let atID = Script.Step(.metadata, Data(recovered.utf8), argument: ["path": "id:recovered"])
        var steps = Self.connecting(allowingNewItems: true) + [
            .init(.list, Self.list([])),
            .init(.list, Self.list([tombstone]), argument: ["path": ""], checksDeletedEntry: true)
        ] + sameDeletion
        if mode == .occupied { steps.append(atDestination) }
        else {
            steps += [vacant] + sameDeletion + [.init(.download, bytes, argument: ["path": "rev:0123456789abcdef"],
                downloadMetadata: Self.withoutTag(earlier))]
            if mode == .changedAfterRead { steps.append(originalReappeared) }
            else {
                steps += sameDeletion + [vacant] + sameDeletion
                let accepted = mode != .unconfirmed
                steps.append(.init(.upload, accepted ? Data(Self.withoutTag(recovered).utf8) : Data(),
                    argument: ["path": "/" + name], status: accepted ? 200 : 503, uploading: bytes))
                if mode == .verified { steps += [atID, atDestination] }
            }
        }
        let wire = Script(steps), session = Self.session(wire)
        let consent = try DropboxConsent.generated(allowingNewItems: true)
        let page = try await session.connect(consent.consent, callback: consent.callback)
        let report = try await session.deletedEntries(in: page)
        let version = try await session.inspectDeletedEntry(try #require(report.items.first).id, from: report, in: page)
        #expect(version.canCopyToNewFile)
        await #expect(throws: FileOperationFailure.invalidRequest) {
            try await session.copyDeletedVersion(version, named: "NOTE.txt", in: page, history: history) { true }
        }
        switch mode {
        case .verified, .unconfirmed, .usedOriginalID:
            let outcome: DropboxPublicationOutcome = mode == .verified ? .created : .needsReview
            #expect(try await session.copyDeletedVersion(version, named: name, in: page, history: history) { true } == outcome)
        case .occupied:
            await #expect(throws: DropboxFailure.nameInUse) {
                try await session.copyDeletedVersion(version, named: name, in: page, history: history) { true }
            }
        case .changedAfterRead:
            await #expect(throws: DropboxFailure.changed) {
                try await session.copyDeletedVersion(version, named: name, in: page, history: history) { true }
            }
        }
        let pending = mode == .unconfirmed || mode == .usedOriginalID
        let records = try await session.pendingPublications(in: page, history: history)
        #expect(records.count == (pending ? 1 : 0))
        if pending {
            #expect(records.first?.intent.excludedOriginalID == "id:note")
            let wire = Script(Self.connecting(allowingNewItems: true) + [.init(.list, Self.list([])), atDestination])
            let fresh = Self.session(wire), auth = try DropboxConsent.generated(allowingNewItems: true)
            let current = try await fresh.connect(auth.consent, callback: auth.callback)
            let coldHistory = DropboxPublicationHistory(stateDirectory: fixture)
            let record = try #require(try await fresh.pendingPublications(in: current, history: coldHistory).first)
            let state: DropboxPublicationState = mode == .usedOriginalID ? .differentItemVisible : .requestedShapeVisible
            #expect(try await fresh.checkPublication(record, in: current, history: coldHistory) == state)
            #expect(await wire.writes == 0)
            #expect(await wire.count == 0)
        }
        #expect(await wire.writes == (pending || mode == .verified ? 1 : 0))
        #expect(await wire.downloads == (mode == .occupied ? 0 : 1))
        #expect(await wire.count == 0)
    }

    @Test func downloadChecksLocalDestinationBeforeReadingAndSupportsMarkedColdUndo() async throws {
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let history = fixture.appendingPathComponent("history")
        let engine = RecoverableFileOperations(journalDirectory: history, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let bytes = Data("A checked Dropbox note\n".utf8)
        let row = Self.readableFile(bytes: bytes.count)
        let metadata = Data(row.utf8)
        let transport = Script(Self.connecting + [
            .init(.list, Self.list([row])),
            .init(.metadata, metadata, argument: ["path": "id:note"]),
            .init(.download, bytes, argument: ["path": "rev:0123456789abcdef"], downloadMetadata: Self.withoutTag(row)),
            .init(.metadata, metadata, argument: ["path": "id:note"]),
        ])
        let session = Self.session(transport)
        let auth = try DropboxConsent.generated()
        let page = try await session.connect(auth.consent, callback: auth.callback)
        let selected = try #require(page.items.first)
        let existing = fixture.appendingPathComponent("Existing.txt")
        let original = Data("Preserve the occupied file".utf8)
        try original.write(to: existing, options: .withoutOverwriting)
        let output = fixture.appendingPathComponent("Output.txt")
        await #expect(throws: FileOperationFailure.conflict) {
            try await session.prepareDownload(selected, in: page, to: existing, using: engine, chosenCloudRoots: [], retaining: true)
        }
        await #expect(throws: FileOperationFailure.cloudTextDestinationUnsupported) {
            try await session.prepareDownload(selected, in: page, to: output, using: engine, chosenCloudRoots: [fixture], retaining: true)
        }
        #expect(await transport.count == 3)
        let plan = try await session.prepareDownload(selected, in: page, to: output, using: engine, chosenCloudRoots: [], retaining: true)
        let result = await engine.performReceivedFile(plan)
        #expect(result.result.disposition == .succeeded)
        #expect(try Data(contentsOf: output) == bytes)
        #expect(try output.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil)
        let cold = RecoverableFileOperations(journalDirectory: history, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let undo = await cold.undo(recordID: try #require(result.recordID))
        #expect(undo.result.disposition == .succeeded)
        #expect(!FileManager.default.fileExists(atPath: output.path))
        #expect(try Data(contentsOf: existing) == original)
        #expect(await transport.count == 0)
    }

    enum StagedDownloadCase: Sendable, CaseIterable { case checked, wrongHeader, wrongBytes, changedAfterRead }

    @Test(arguments: StagedDownloadCase.allCases)
    func streamsOneCheckedDropboxFileWithTheProviderContentHash(_ mode: StagedDownloadCase) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let state = root.appendingPathComponent("State", isDirectory: true)
        try await PrivateStateDirectory(directory: state).prepare()
        let history = root.appendingPathComponent("History", isDirectory: true)
        let engine = RecoverableFileOperations(journalDirectory: history, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let count = (16 << 20) + 37
        let body = Data(repeating: mode == .wrongBytes ? 82 : 81, count: count)
        let row = #"{".tag":"file","id":"id:note","name":"Note.txt","path_lower":"/note.txt","size":\#(count),"rev":"0123456789abcdef","content_hash":"0890b2ae2492933e3c808f71542f9d596c401453fb5b1a25e92ee5120b64e986"}"#
        let later = row.replacingOccurrences(of: "0123456789abcdef", with: "1123456789abcdef")
        var answer: [Script.Step] = Self.connecting + [
            .init(.list, Self.list([row])),
            .init(.metadata, Data(row.utf8), argument: ["path": "id:note"]),
            .init(.download, body, argument: ["path": "rev:0123456789abcdef"],
                downloadMetadata: Self.withoutTag(mode == .wrongHeader ? later : row)),
        ]
        if mode == .checked || mode == .changedAfterRead {
            answer.append(.init(.metadata, Data((mode == .changedAfterRead ? later : row).utf8), argument: ["path": "id:note"]))
        }
        let script = Script(answer), session = Self.session(script)
        let auth = try DropboxConsent.generated()
        let page = try await session.connect(auth.consent, callback: auth.callback)
        let item = try #require(page.items.first)
        #expect(!item.canDownload && item.requiresDownloadStaging)
        let output = root.appendingPathComponent("Received.txt")
        await #expect(throws: DropboxFailure.downloadStagingUnavailable) {
            try await session.prepareDownload(item, in: page, to: output, using: engine, chosenCloudRoots: [], retaining: true)
        }
        let prepare = {
            try await session.prepareDownload(item, in: page, to: output, using: engine, chosenCloudRoots: [], retaining: true,
                stagingIn: state, receivedBytes: { received, total in #expect(total == count && (1...count).contains(received)) })
        }
        if mode == .checked {
            let plan = try await prepare()
            #expect(!FileManager.default.fileExists(atPath: output.path))
            let result = await engine.performReceivedFile(plan)
            let saved = try Data(contentsOf: output)
            #expect(result.result.disposition == .succeeded && saved == body)
            #expect(try output.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil)
            let cold = RecoverableFileOperations(journalDirectory: history, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
            #expect(await cold.undo(recordID: try #require(result.recordID)).result.disposition == .succeeded)
        } else {
            await #expect(throws: DropboxFailure.changed) { try await prepare() }
        }
        #expect(!FileManager.default.fileExists(atPath: output.path))
        #expect(!FileManager.default.fileExists(atPath: state.appendingPathComponent("dropbox-download-staging/.receiving").path))
        #expect(await script.count == 0)
        #expect(await script.writes == 0)
    }

    enum FolderDownloadCase: Sendable, CaseIterable { case verified, sharedMember, mountedFolder, lateChangedRevision }

    @Test(arguments: FolderDownloadCase.allCases)
    func downloadsOnlyAnUnchangedDropboxFolderWithCheckedRevisions(_ mode: FolderDownloadCase) async throws {
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let history = fixture.appendingPathComponent("History")
        let engine = RecoverableFileOperations(journalDirectory: history, receivedFolderPublicQuarantinePolicy: .sourceQualification)
        let folder = #"{".tag":"folder","id":"id:reports","name":"Reports","path_lower":"/reports"}"#
        let child = #"{".tag":"folder","id":"id:child","name":"Nested","path_lower":"/reports/nested"}"#
        let mounted = String(child.dropLast()) + #","sharing_info":{}}"#
        let body = Data("One exact folder revision.\n".utf8)
        let digest = try DropboxContentHash.compute(body)
        let version = "0123456789abcdef"
        func file(shared: Bool = false, revision: String = "0123456789abcdef") -> String {
            """
            {".tag":"file","id":"id:note","name":"Outline.txt","path_lower":"/reports/nested/outline.txt",
             "size":\(body.count),"rev":"\(revision)","content_hash":"\(digest)","has_explicit_shared_members":\(shared)}
            """
        }
        let exactFile = file()
        let root: Script.Step = .init(.metadata, Data(folder.utf8), argument: ["path": "id:reports"])
        let nested: Script.Step = .init(.metadata, Data(child.utf8), argument: ["path": "id:child"])
        func inventory(_ row: String, mountedChild: Bool = false) -> [Script.Step] {
            var steps: [Script.Step] = [root,
                .init(.list, Self.list([mountedChild ? mounted : child]), argument: ["path": "id:reports"], checksFolderDownload: true),
                root]
            if !mountedChild {
                steps += [root, nested, .init(.list, Self.list([row]), argument: ["path": "id:child"], checksFolderDownload: true),
                          root, nested]
            }
            return steps
        }
        let reading: [Script.Step] = [root, nested,
            .init(.metadata, Data(exactFile.utf8), argument: ["path": "id:note"], checksSharing: true),
            .init(.download, body, argument: ["path": "rev:" + version], downloadMetadata: Self.withoutTag(exactFile)),
            root, nested, .init(.metadata, Data(exactFile.utf8), argument: ["path": "id:note"], checksSharing: true)]
        var steps = Self.connecting + [.init(.list, Self.list([folder]))]
        steps += inventory(mode == .sharedMember ? file(shared: true) : exactFile, mountedChild: mode == .mountedFolder)
        if mode == .verified || mode == .lateChangedRevision {
            steps += inventory(exactFile) + reading + inventory(mode == .verified ? exactFile : file(revision: "0123456789abcdff"))
        }
        let transport = Script(steps)
        let session = Self.session(transport), auth = try DropboxConsent.generated()
        let page = try await session.connect(auth.consent, callback: auth.callback)
        let row = try #require(page.items.first)
        #expect(page.canDownloadFolder(row) && !page.canCreateItems)
        if mode == .sharedMember || mode == .mountedFolder {
            await #expect(throws: DropboxFailure.folderDownloadUnavailable) {
                try await session.inspectFolderDownload(row, in: page)
            }
        } else {
            let offer = try await session.inspectFolderDownload(row, in: page)
            #expect(offer.name == "Reports" && offer.fileCount == 1 && offer.folderCount == 1 && offer.logicalBytes == body.count)
            let output = fixture.appendingPathComponent("Received", isDirectory: true)
            let occupied = fixture.appendingPathComponent("Occupied", isDirectory: true)
            try FileManager.default.createDirectory(at: occupied, withIntermediateDirectories: false)
            await #expect(throws: FileOperationFailure.conflict) {
                try await session.prepareFolderDownload(offer, in: page, to: occupied, using: engine, chosenCloudRoots: [], retaining: true)
            }
            if mode == .lateChangedRevision {
                await #expect(throws: DropboxFailure.changed) {
                    try await session.prepareFolderDownload(offer, in: page, to: output, using: engine, chosenCloudRoots: [], retaining: true)
                }
                #expect(!FileManager.default.fileExists(atPath: output.path))
            } else {
                let plan = try await session.prepareFolderDownload(offer, in: page, to: output, using: engine, chosenCloudRoots: [], retaining: true)
                let result = await engine.performReceivedDirectory(plan)
                #expect(result.result.disposition == .succeeded)
                let nested = output.appendingPathComponent("Nested", isDirectory: true)
                let file = nested.appendingPathComponent("Outline.txt")
                #expect(try Data(contentsOf: file) == body)
                for url in [output, nested, file] {
                    #expect(try url.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false)
                }
                let cold = RecoverableFileOperations(journalDirectory: history, receivedFolderPublicQuarantinePolicy: .sourceQualification)
                let undone = await cold.undo(recordID: try #require(result.recordID))
                #expect(undone.result.disposition == .succeeded)
                #expect(!FileManager.default.fileExists(atPath: output.path) && FileManager.default.fileExists(atPath: occupied.path))
            }
        }
        #expect(await transport.count == 0)
        #expect(await transport.writes == 0)
    }

    private static func readableFile(bytes: Int) -> String {
        """
            {".tag":"file","id":"id:note","name":"Note.txt","path_lower":"/note.txt","size":\(bytes),
            "rev":"0123456789abcdef","content_hash":"f814a036208e58bed2241c1de84dd8fdcdea54898b270f89e9a597fdd3c35b6a"}
            """
    }

    private static func withoutTag(_ file: String) -> String {
        file.replacingOccurrences(of: #"".tag":"file","#, with: "")
    }

    private static func renamedFile(_ file: String) -> String {
        file.replacingOccurrences(of: "Note.txt", with: "Renamed.txt").replacingOccurrences(of: "/note.txt", with: "/renamed.txt")
    }

    private static func checkedMetadata(_ file: String, at path: String, shared: Bool = false) -> Script.Step {
        let checked = "{\"has_explicit_shared_members\":\(shared)," + file.dropFirst()
        return .init(.metadata, Data(checked.utf8), argument: ["path": path], checksSharing: true)
    }

    private static func renamePreparation(_ file: String) -> [Script.Step] {
        [checkedMetadata(file, at: "/Note.txt"), checkedMetadata(file, at: "id:note"),
         .init(.metadata, missing, argument: ["path": "/Renamed.txt"], status: 409),
         checkedMetadata(file, at: "/Note.txt"), checkedMetadata(file, at: "id:note")]
    }

    private static let updatedRevision = "1123456789abcdef"

    private static func updatedFile(_ bytes: Data, revision: String = updatedRevision) throws -> String {
        """
        {".tag":"file","id":"id:note","name":"Note.txt","path_lower":"/note.txt","size":\(bytes.count),
         "rev":"\(revision)","content_hash":"\(try DropboxContentHash.compute(bytes))"}
        """
    }

    private static func sizedDraftText(_ size: Int, fill: UInt8) -> Data {
        var bytes = Data([0xef, 0xbb, 0xbf])
        let line = Data(repeating: fill, count: 160) + Data(" — 😀\r\n".utf8)
        let completeLines = (size - bytes.count) / line.count
        for _ in 0..<completeLines { bytes.append(line) }
        bytes.append(Data(repeating: fill, count: size - bytes.count))
        return bytes
    }

    private static func updateMetadata(_ file: String) -> [Script.Step] {
        [checkedMetadata(file, at: "/Note.txt"), checkedMetadata(file, at: "id:note")]
    }

    private static func readText(_ file: String, bytes: Data, revision: String = "0123456789abcdef") -> [Script.Step] {
        [ .init(.metadata, Data(file.utf8), argument: ["path": "id:note"]),
          .init(.download, bytes, argument: ["path": "rev:" + revision], downloadMetadata: withoutTag(file)),
          .init(.metadata, Data(file.utf8), argument: ["path": "id:note"]) ]
    }

    private static func updateSubmission(_ reply: String, bytes: Data, status: Int = 200) -> Script.Step {
        .init(.upload, Data(withoutTag(reply).utf8), argument: ["path": "id:note"], status: status, uploading: bytes,
              updateRevision: "0123456789abcdef")
    }

    private static let missing = Data(#"{"error":{".tag":"path","path":{".tag":"not_found"}}}"#.utf8)
    private static var connecting: [Script.Step] { connecting(allowingNewItems: false) }

    private static func connecting(allowingNewItems: Bool) -> [Script.Step] {
        let scope = "account_info.read files.metadata.read files.content.read" + (allowingNewItems ? " files.content.write" : "")
        return [
            .init(.token, token(scope: scope)),
            .init(.account, Data(#"{"account_id":"dbid:generated","disabled":false}"#.utf8)),
        ]
    }

    private static func token(scope: String = "files.metadata.read account_info.read files.content.read") -> Data {
        Data("""
            {"access_token":"generated-bearer","token_type":"bearer","expires_in":3600,"scope":"\(scope)","account_id":"dbid:generated"}
            """.utf8)
    }

    private static func personalAccount(namespace: String = "1842", home: String? = nil, team: String = "null") -> Data {
        Data("""
            {"account_id":"dbid:generated","disabled":false,"team":\(team),"is_paired":true,
            "account_type":{".tag":"pro"},"root_info":{".tag":"user","root_namespace_id":"\(namespace)",
            "home_namespace_id":"\(home ?? namespace)"}}
            """.utf8)
    }

    private static func list(_ rows: [String], cursor: String = "done", more: Bool = false) -> Data {
        Data("""
            {"entries":[\(rows.joined(separator: ","))],"cursor":"\(cursor)","has_more":\(more)}
            """.utf8)
    }

    private static func session(_ script: Script) -> DropboxSession {
        DropboxSession(http: .init { request, limit in try await script.send(request, limit: limit) })
    }

    private actor Script {
        struct Step: Sendable {
            let endpoint: DropboxEndpoint
            let body: Data
            let argument: [String: String]
            let downloadMetadata: String?
            let status: Int
            let uploading: Data?
            let checksSharing: Bool
            let searchScope: String?
            let updateRevision: String?
            let checksFolderDownload: Bool
            let checksEmptyFolder: Bool
            let checksDeletedEntry: Bool
            let staged: Bool

            init(_ endpoint: DropboxEndpoint, _ body: Data, argument: [String: String] = [:], downloadMetadata: String? = nil,
                 status: Int = 200, uploading: Data? = nil, checksSharing: Bool = false, updateRevision: String? = nil,
                 searchScope: String? = nil, checksFolderDownload: Bool = false, checksEmptyFolder: Bool = false, staged: Bool = false,
                 checksDeletedEntry: Bool = false) {
                self.endpoint = endpoint
                self.body = body
                self.argument = argument
                self.downloadMetadata = downloadMetadata
                self.status = status
                self.uploading = uploading
                self.checksSharing = checksSharing
                self.searchScope = searchScope
                self.updateRevision = updateRevision
                self.checksFolderDownload = checksFolderDownload
                self.checksEmptyFolder = checksEmptyFolder
                self.checksDeletedEntry = checksDeletedEntry
                self.staged = staged
            }
        }

        private var steps: [Step]
        private let personalRoot: String?
        private(set) var writes = 0
        private(set) var downloads = 0
        var count: Int { steps.count }
        init(_ steps: [Step], personalRoot: String? = nil) { self.steps = steps; self.personalRoot = personalRoot }

        func send(_ request: URLRequest, limit: Int) throws -> DropboxHTTP.Reply {
            guard !steps.isEmpty else { Issue.record("Unexpected Dropbox request"); throw DropboxFailure.unexpectedReply }
            let step = steps.removeFirst()
            #expect(request.url == step.endpoint.url && request.httpMethod == "POST")
            #expect(step.body.count <= limit)
            if [.newFolder, .upload, .rename, .trash].contains(step.endpoint) { writes += 1 }
            if step.endpoint == .download { downloads += 1 }
            if step.endpoint == .token {
                #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            } else {
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer generated-bearer")
                let root = step.endpoint.usesPathRoot ? personalRoot.map { #"{".tag":"root","root":"\#($0)"}"# } : nil
                #expect(request.value(forHTTPHeaderField: "Dropbox-API-Path-Root") == root)
                if step.endpoint == .account { #expect(request.httpBody == Data("null".utf8)) }
                if step.endpoint == .spaceUsage { #expect(request.httpBody == nil) }
            }
            if !step.argument.isEmpty {
                let body: Data
                if step.endpoint == .download || step.endpoint == .upload {
                    if step.endpoint == .download {
                        #expect(request.httpBody == nil && request.value(forHTTPHeaderField: "Accept-Encoding") == "identity")
                    } else {
                        if step.staged {
                            let expected = try #require(step.uploading)
                            let stream = try #require(request.httpBodyStream)
                            #expect(request.httpBody == nil && request.value(forHTTPHeaderField: "Content-Length") == String(expected.count))
                            #expect(try Self.read(stream, limit: expected.count) == expected)
                        } else { #expect(request.httpBody == (step.uploading ?? Data())) }
                        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/octet-stream")
                    }
                    let header = try #require(request.value(forHTTPHeaderField: "Dropbox-API-Arg"))
                    #expect(header.utf8.allSatisfy { $0 < 127 })
                    body = Data(header.utf8)
                } else {
                    body = try #require(request.httpBody)
                }
                let values: [String: Any]
                if step.endpoint == .token {
                    let wire = try #require(String(data: body, encoding: .utf8))
                    let parts = try #require(URLComponents(string: "https://example.test/?" + wire))
                    let fields = try #require(parts.queryItems)
                    let pairs = fields.map { ($0.name, $0.value ?? "") }
                    #expect(Set(pairs.map(\.0)).count == pairs.count)
                    values = Dictionary(pairs, uniquingKeysWith: { first, _ in first })
                    #expect(values["client_secret"] == nil)
                } else {
                    values = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
                }
                for (key, expected) in step.argument { #expect(values[key] as? String == expected) }
                if step.checksFolderDownload {
                    #expect(values["include_has_explicit_shared_members"] as? Bool == true)
                    #expect(values["include_mounted_folders"] as? Bool == true)
                    #expect(values["include_non_downloadable_files"] as? Bool == true)
                    #expect(values["recursive"] as? Bool == false)
                }
                if step.checksEmptyFolder {
                    #expect(values["limit"] as? Int == 1 && values["recursive"] as? Bool == false)
                    #expect(values["include_mounted_folders"] as? Bool == true && values["include_non_downloadable_files"] as? Bool == true)
                    #expect(values["include_deleted"] as? Bool == false)
                }
                if step.endpoint == .upload {
                    let mode = values["mode"] as? [String: String]
                    if let revision = step.updateRevision { #expect(mode == [".tag": "update", "update": revision]) }
                    else { #expect(mode == [".tag": "add"]) }
                    #expect(values["autorename"] as? Bool == false && values["strict_conflict"] as? Bool == true)
                    let expectedHash = try DropboxContentHash.compute(step.uploading ?? Data())
                    #expect(values["content_hash"] as? String == expectedHash)
                }
                if step.endpoint == .newFolder { #expect(values["autorename"] as? Bool == false) }
                if step.endpoint == .rename {
                    #expect(values["autorename"] as? Bool == false && values["allow_ownership_transfer"] as? Bool == false)
                    #expect(values.count == 4)
                }
                if step.endpoint == .trash { #expect(Set(values.keys) == ["path", "parent_rev"]) }
                if let path = step.searchScope {
                    let options = try #require(values["options"] as? [String: Any])
                    #expect(Set(values.keys) == ["query", "options"] && Set(options.keys) == ["path", "filename_only", "max_results"])
                    #expect(options["path"] as? String == path && options["filename_only"] as? Bool == true && options["max_results"] as? Int == 40)
                }
                if step.endpoint == .metadata {
                    #expect((values["include_has_explicit_shared_members"] as? Bool) == (step.checksSharing ? true : nil))
                    #expect((values["include_deleted"] as? Bool) == (step.checksDeletedEntry ? true : nil))
                }
                if step.endpoint == .list, step.checksDeletedEntry {
                    #expect(values["include_deleted"] as? Bool == true && values["include_mounted_folders"] as? Bool == false
                        && values["recursive"] as? Bool == false)
                }
                if step.endpoint == .listRevisions {
                    #expect(values["mode"] as? [String: String] == [".tag": step.checksDeletedEntry ? "path" : "id"]
                        && values["limit"] as? Int == (step.checksDeletedEntry ? 1 : 20))
                    #expect(Set(values.keys) == ["path", "mode", "limit"])
                }
            }
            return .init(status: step.status, body: step.body, fileMetadata: step.downloadMetadata)
        }

        private static func read(_ stream: InputStream, limit: Int) throws -> Data {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 64 << 10), result = Data()
            while true {
                let read = stream.read(&buffer, maxLength: buffer.count)
                guard read >= 0, read <= limit - result.count else { throw DropboxFailure.unexpectedReply }
                if read == 0 { return result }
                result.append(contentsOf: buffer.prefix(read))
            }
        }
    }
}
