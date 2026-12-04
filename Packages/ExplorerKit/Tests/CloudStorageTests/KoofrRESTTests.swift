import Foundation
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import CloudStorage
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import LocalStorage
import Testing

#if DEBUG
@Suite struct KoofrRESTTests {
    @Test func rememberedConnectionsBindThePrimaryMountAndKeepCreationConsent() async throws {
        let keychain = GeneratedLoginKeychain()
        let store = KoofrRESTSavedConnection(backend: keychain)
        let writable = Self.primary.replacingOccurrences(of: #""OWNER":true"#, with: #""OWNER":true,"WRITE":true"#)
        let start = [Self.user, Self.mounts(writable), Step(Self.mountPath, writable),
                     Self.list(Self.rootFiles), Self.user, Self.mounts(writable)]
        let wire = Wire(start + start)
        let session = try Self.session(wire, allowingWrites: true, allowingOriginalTextSave: true)
        let first = try await session.openRoot()
        #expect(first.canOfferFileCopies && first.canOfferOriginalTextSave && first.accountDisplayName == Self.email)
        let saved = try await session.rememberConnection(in: store, from: first, nickname: "Work")
        let readOnlyInput = Wire(start)
        let readOnly = try Self.session(readOnlyInput)
        let readOnlyPage = try await readOnly.openRoot()
        let browseOnly = try await readOnly.rememberConnection(in: store, from: readOnlyPage, nickname: "Browse")
        #expect(try await store.savedShortcuts().count == 2)
        #expect(saved.id != browseOnly.id && keychain.credentialReadCount == 0)

        let cold = KoofrRESTSavedConnection(backend: keychain)
        let renamed = try await cold.rename(saved, to: "Studio")
        #expect(renamed.id == saved.id && renamed.nickname == "Studio")
        await #expect(throws: KoofrRESTSavedConnection.Failure.missing) { try await cold.forget(matching: saved) }
        let reopened = try await cold.reconnect(renamed, opening: Self.opener(wire))
        #expect(reopened.page.canOfferFileCopies && reopened.page.canOfferOriginalTextSave && reopened.page.id != first.id)
        #expect(await wire.consumedExactly)
        await reopened.session.disconnect()

        let revoked = Wire(Self.begin + [Self.list(Self.rootFiles)] + Self.end)
        let withoutPermission = try await cold.reconnect(renamed, opening: Self.opener(revoked))
        #expect(!withoutPermission.page.canOfferFileCopies && !withoutPermission.page.canOfferOriginalTextSave
            && withoutPermission.page.items.count == 1)
        #expect(await revoked.consumedExactly)
        await withoutPermission.session.disconnect()
        let restoredReadOnly = Wire(start)
        let browsing = try await cold.reconnect(browseOnly, opening: Self.opener(restoredReadOnly))
        #expect(!browsing.page.canOfferFileCopies && !browsing.page.canOfferOriginalTextSave)
        #expect(await restoredReadOnly.consumedExactly)
        await browsing.session.disconnect()

        let changed = Wire([Self.user, Self.mounts(writable.replacingOccurrences(of: "mount-main", with: "different-root"))])
        await #expect(throws: KoofrRESTFailure.changed) {
            try await cold.reconnect(renamed, opening: Self.opener(changed))
        }
        #expect(await changed.consumedExactly)
        try await cold.forget(matching: renamed)
        #expect(try await cold.savedShortcuts() == [browseOnly])
        await #expect(throws: KoofrRESTSavedConnection.Failure.missing) {
            try await cold.reconnect(renamed, opening: Self.opener(changed))
        }
    }

    @Test func rememberedFolderSaveConsentDoesNotGrantRootEdits() async throws {
        let store = KoofrRESTSavedConnection(backend: GeneratedLoginKeychain())
        let writable = Self.primary.replacingOccurrences(of: #""OWNER":true"#, with: #""OWNER":true,"WRITE":true"#)
        let begin = [Self.user, Self.mounts(writable), Step(Self.mountPath, writable)]
        let end = [Self.user, Self.mounts(writable)]
        let rootSteps = begin + [Self.list(Self.rootFiles)] + end
        let checkedFolderInfo = String(Self.rootFiles.dropLast()) + #","path":"/\#(Self.childName)"}"#
        let childInfo = Step(Self.mountPath + "/files/info", checkedFolderInfo, encodedPath: Self.encodedChild)
        let childSteps = begin + [childInfo, Self.list(Self.childFiles, in: Self.encodedChild), childInfo] + end
        let wire = Wire(rootSteps + rootSteps + childSteps)
        let session = try Self.session(wire, allowingFolderTextSave: true)
        let first = try await session.openRoot()
        let shortcut = try await session.rememberConnection(in: store, from: first, nickname: "Generated Folder Editing")
        let reopened = try await store.reconnect(shortcut, opening: Self.opener(wire))
        let folder = try #require(reopened.page.items.first)
        let page = try await reopened.session.openFolder(folder.id, in: reopened.page)
        #expect(!first.canOfferOriginalTextSave && !reopened.page.canOfferOriginalTextSave && page.canOfferOriginalTextSave)
        #expect(!page.canOfferNewFile)
        #expect(await wire.consumedExactly)
    }

    @Test(arguments: [false, true])
    func rememberedFolderFileConsentKeepsItsOriginalScope(allowsCopies: Bool) async throws {
        let store = KoofrRESTSavedConnection(backend: GeneratedLoginKeychain())
        let writable = Self.primary.replacingOccurrences(of: #""OWNER":true"#, with: #""OWNER":true,"WRITE":true"#)
        let start = [Self.user, Self.mounts(writable), Step(Self.mountPath, writable)]
        let end = [Self.user, Self.mounts(writable)]
        let root = start + [Self.list(Self.rootFiles)] + end
        let checkedFolderInfo = String(Self.rootFiles.dropLast()) + #","path":"/\#(Self.childName)"}"#
        let childInfo = Step(Self.mountPath + "/files/info", checkedFolderInfo, encodedPath: Self.encodedChild)
        let child = start + [childInfo, Self.list(Self.childFiles, in: Self.encodedChild), childInfo] + end
        let wire = Wire(root + root + child)
        let writer = try Self.session(wire, allowingEmptyFilesInFolders: !allowsCopies, allowingCopiesInFolders: allowsCopies)
        let first = try await writer.openRoot()
        let shortcut = try await writer.rememberConnection(in: store, from: first, nickname: "Generated Koofr folder")
        let reopened = try await store.reconnect(shortcut, opening: Self.opener(wire))
        #expect(!first.canOfferNewFile && !reopened.page.canOfferFileCopies)
        let item = try #require(reopened.page.items.first)
        let page = try await reopened.session.openFolder(item.id, in: reopened.page)
        #expect(page.canOfferNewFile && page.canOfferFileCopies == allowsCopies)
        #expect(page.maximumUploadFiles == (allowsCopies ? 1 : 0))
        #expect(await wire.consumedExactly)
    }

    @Test(arguments: [false, true], [false, true])
    func rememberedRenameAndMoveConsentStayIndependent(includingFolders: Bool, allowingMove: Bool) async throws {
        let store = KoofrRESTSavedConnection(backend: GeneratedLoginKeychain())
        let writable = Self.primary.replacingOccurrences(of: #""OWNER":true"#, with: #""OWNER":true,"WRITE":true"#)
        let file = #"{"name":"Checked.txt","type":"file","size":0,"modified":1234567890,"hash":"d41d8cd98f00b204e9800998ecf8427e"}"#
        let begin = [Self.user, Self.mounts(writable), Step(Self.mountPath, writable)]
        let end = [Self.user, Self.mounts(writable)]
        let rootSteps = begin + [Self.list(Self.rootFiles + "," + file)] + end
        let checkedFolderInfo = String(Self.rootFiles.dropLast()) + #","path":"/\#(Self.childName)"}"#
        let childInfo = Step(Self.mountPath + "/files/info", checkedFolderInfo, encodedPath: Self.encodedChild)
        let childSteps = begin + [childInfo, Self.list(file, in: Self.encodedChild), childInfo] + end
        let wire = Wire(rootSteps + rootSteps + rootSteps + childSteps)
        let one = try Self.session(wire, allowingFileRename: true, allowingRenameInFolders: includingFolders, allowingFileMove: allowingMove)
        let first = try await one.openRoot()
        let shortcut = try await one.rememberConnection(in: store, from: first, nickname: "Rename")
        let readOnly = try Self.session(wire)
        let browse = try await readOnly.openRoot()
        let reopened = try await store.reconnect(shortcut, opening: Self.opener(wire))
        #expect(first.items.first { !$0.isFolder }.map { first.canRenameFile($0.id) } == true)
        #expect(browse.items.first { !$0.isFolder }.map { browse.canRenameFile($0.id) } == false)
        #expect(reopened.page.items.first { !$0.isFolder }.map { reopened.page.canRenameFile($0.id) } == true)
        #expect(!browse.canOfferFileMoves && reopened.page.canOfferFileMoves == allowingMove)
        #expect(!reopened.page.canOfferNewFile && !reopened.page.canOfferOriginalTextSave)
        let folder = try #require(reopened.page.items.first { $0.isFolder })
        let child = try await reopened.session.openFolder(folder.id, in: reopened.page)
        #expect(child.items.first.map { child.canRenameFile($0.id) } == includingFolders)
        #expect(child.canOfferFileMoves == allowingMove)
        #expect(!child.canOfferNewFile && !child.canOfferOriginalTextSave)
        #expect(await wire.consumedExactly)
    }

    @Test func readsOnlyTheOwnedPrimaryMountAndNavigatesCurrentMetadataPages() async throws {
        let rootSteps = Self.begin + [Self.list(Self.rootFiles)] + Self.end
        let selectedList = Self.list(Self.childFiles, in: Self.encodedChild)
        let childSteps = Self.begin + [Self.childInfo, selectedList, Self.childInfo] + Self.end
        let refreshSteps = Self.begin + [Self.updatedInfo, selectedList, Self.updatedInfo] + Self.end
        let wire = Wire(rootSteps + childSteps + refreshSteps + rootSteps)
        let session = try Self.session(wire)
        let root = try await session.openRoot()
        let folder = try #require(root.items.first)
        #expect(root.folderNames.isEmpty && folder.isFolder && folder.name == Self.childName)
        let child = try await session.openFolder(folder.id, in: root)
        #expect(child.folderNames == [Self.childName])
        #expect(child.items.count == 1 && child.items.first?.byteCount == 12)
        await #expect(throws: KoofrRESTFailure.changed) { try await session.openFolder(folder.id, in: root) }
        let refreshed = try await session.refresh(child)
        #expect(refreshed.id != child.id && refreshed.folderNames == child.folderNames)
        let parent = try await session.openParent(in: refreshed)
        #expect(parent.folderNames.isEmpty && parent.id != root.id)
        #expect(await wire.consumedExactly)
    }

    @Test func holdsSharedExternalAmbiguousAndUnprovenPrimaryMounts() async throws {
        let alternatives = [
            Self.external,
            Self.primary.replacingOccurrences(of: #""isShared":false"#, with: #""isShared":true"#),
            Self.primary.replacingOccurrences(of: #","OWNER":true"#, with: ""),
            Self.primary.replacingOccurrences(of: #""id":"user-a"}"#, with: #""id":"another-user"}"#),
            Self.primary.replacingOccurrences(of: #""type":"device""#, with: #""type":"import""#),
            Self.primary.replacingOccurrences(of: #""mount-main""#, with: #""primary""#),
            Self.primary + "," + Self.external.replacingOccurrences(of: #""isPrimary":false"#, with: #""isPrimary":true"#)
        ]
        for mounts in alternatives {
            let wire = Wire([Self.user, Self.mounts(mounts)])
            let session = try Self.session(wire)
            await #expect(throws: KoofrRESTFailure.changed) { try await session.openRoot() }
            #expect(await wire.consumedExactly)
        }
        let inconsistent = Wire([Self.user, Self.mounts(), .init(Self.mountPath, Self.external)])
        let session = try Self.session(inconsistent)
        await #expect(throws: KoofrRESTFailure.changed) { try await session.openRoot() }
        #expect(await inconsistent.consumedExactly)
    }

    @Test func usesOnlyTheCheckedPrimaryMountDetailsAndRefreshesSpace() async throws {
        let external = Self.withStorage(#""spaceTotal":8192,"spaceUsed":8191"#, in: Self.external)
        let primary = Self.withStorage(#""spaceTotal":9999,"spaceUsed":9998"#, in: Self.primary)
        let inventory = Self.mounts(external + "," + primary)
        func folderRead(_ fields: String) -> [Step] {
            let detail = Step(Self.mountPath, Self.withStorage(fields, in: Self.primary))
            return [Self.user, inventory, detail, Self.list(Self.rootFiles), Self.user, inventory]
        }
        let wire = Wire(folderRead(#""spaceTotal":3072,"spaceUsed":768"#)
            + folderRead(#""spaceTotal":3072,"spaceUsed":3072"#) + folderRead(""))
        let session = try Self.session(wire)
        let first = try await session.openRoot()
        #expect(first.storageUsage == .init(usedBytes: 768 << 20, totalBytes: 3072 << 20))
        let second = try await session.refresh(first)
        #expect(second.storageUsage == .init(usedBytes: 3072 << 20, totalBytes: 3072 << 20))
        let third = try await session.refresh(second)
        #expect(third.storageUsage == nil && third.items.first?.name == Self.childName)
        #expect(await wire.consumedExactly)
    }

    @Test(arguments: [
        #""spaceTotal":1024,"spaceUsed":0"#,
        #""spaceTotal":0,"spaceUsed":0"#,
        #""spaceTotal":1024,"spaceUsed":-1"#,
        #""spaceTotal":1024,"spaceUsed":1025"#,
        #""spaceTotal":17592186044416,"spaceUsed":0"#,
        #""spaceTotal":1024,"spaceUsed":"0""#,
        #""spaceTotal":1024,"spaceUsed":1.5"#,
        #""spaceTotal":1024,"spaceUsed":false"#,
        #""spaceTotal":1024,"spaceUsed":{}"#,
        #""spaceTotal":1024,"spaceUsed":null"#,
        #""spaceUsed":0"#
    ])
    func keepsBrowsingWhenSpaceIsUnreportedOrInvalid(_ fields: String) async throws {
        let detail = Step(Self.mountPath, Self.withStorage(fields, in: Self.primary))
        let wire = Wire([Self.user, Self.mounts(), detail, Self.list(Self.rootFiles)] + Self.end)
        let session = try Self.session(wire)
        let page = try await session.openRoot()
        if fields == #""spaceTotal":1024,"spaceUsed":0"# {
            #expect(page.storageUsage == .init(usedBytes: 0, totalBytes: 1024 << 20))
        } else {
            #expect(page.storageUsage == nil)
        }
        #expect(page.items.first?.name == Self.childName)
        #expect(await wire.consumedExactly)
    }

    @Test func rejectsChangedAccountAtHandoffAndOnTheNextRead() async throws {
        let wrong = Step("/api/v2/user", #"{"id":"user-b","email":"generated@example.test"}"#)
        let late = Wire(Self.begin + [Self.list(Self.rootFiles), wrong])
        let lateSession = try Self.session(late)
        await #expect(throws: KoofrRESTFailure.changed) { try await lateSession.openRoot() }
        #expect(await late.consumedExactly)

        let established = Wire(Self.begin + [Self.list(Self.rootFiles)] + Self.end + [wrong])
        let establishedSession = try Self.session(established)
        let root = try await establishedSession.openRoot()
        await #expect(throws: KoofrRESTFailure.changed) { try await establishedSession.refresh(root) }
        #expect(await established.consumedExactly)
    }

    @Test func refusesAChangedPrimaryMountAfterListing() async throws {
        let replacement = Self.primary.replacingOccurrences(of: "mount-main", with: "new-mount")
        let wire = Wire(Self.begin + [Self.list(Self.rootFiles), Self.user, Self.mounts(replacement)])
        let session = try Self.session(wire)
        await #expect(throws: KoofrRESTFailure.changed) { try await session.openRoot() }
        #expect(await wire.consumedExactly)
    }

    @Test func checksSelectedDirectoryBeforeAndAfterReadingChildren() async throws {
        let initial = Self.begin + [Self.list(Self.rootFiles)] + Self.end
        let firstChanged = Wire(initial + Self.begin + [Self.updatedInfo])
        let firstSession = try Self.session(firstChanged)
        let firstRoot = try await firstSession.openRoot()
        let first = try #require(firstRoot.items.first)
        await #expect(throws: KoofrRESTFailure.changed) { try await firstSession.openFolder(first.id, in: firstRoot) }
        #expect(await firstChanged.consumedExactly)

        let laterChanged = Wire(initial + Self.begin + [
            Self.childInfo, Self.list(Self.childFiles, in: Self.encodedChild), Self.updatedInfo
        ])
        let laterSession = try Self.session(laterChanged)
        let laterRoot = try await laterSession.openRoot()
        let later = try #require(laterRoot.items.first)
        await #expect(throws: KoofrRESTFailure.changed) { try await laterSession.openFolder(later.id, in: laterRoot) }
        #expect(await laterChanged.consumedExactly)
    }

    @Test func refusesAmbiguousOrOversizedMetadataInsteadOfPublishingATruncatedPage() async throws {
        let invalid = [
            #"{"name":"..","type":"dir"}"#,
            #"{"name":"Reports","type":"dir","path":"/Other/Reports"}"#,
            #"{"name":"Reports","type":"dir"},{"name":"reports","type":"file"}"#
        ]
        for files in invalid {
            let wire = Wire(Self.begin + [Self.list(files)])
            let session = try Self.session(wire)
            await #expect(throws: KoofrRESTFailure.unexpectedReply) { try await session.openRoot() }
            #expect(await wire.consumedExactly)
        }
        let many = (0..<513).map { #"{"name":"Item\#($0)","type":"file"}"# }.joined(separator: ",")
        for files in [many, String(repeating: "X", count: (192 << 10) + 1)] {
            let wire = Wire(Self.begin + [Self.list(files)])
            let session = try Self.session(wire)
            await #expect(throws: KoofrRESTFailure.responseLimit) { try await session.openRoot() }
            #expect(await wire.consumedExactly)
        }
    }

    @Test func refusesAnUnexpectedRedirectWithoutFollowingIt() async throws {
        let wire = Wire([.init("/api/v2/user", "", status: 302)])
        let session = try Self.session(wire)
        await #expect(throws: KoofrRESTFailure.unexpectedReply) { try await session.openRoot() }
        #expect(await wire.consumedExactly)
    }

    @Test func disconnectCancelsAndDrainsAnInFlightRead() async throws {
        let wire = Wire([Self.user])
        let (started, signal) = AsyncStream<Void>.makeStream()
        let session = try KoofrRESTSession(email: Self.email, appPassword: Self.password) { request, limit in
            let reply = try await wire.send(request, limit: limit)
            signal.yield(())
            try await Task.sleep(for: .seconds(5))
            return reply
        }
        let opening = Task {
            defer { signal.finish() }
            return try await session.openRoot()
        }
        var iterator = started.makeAsyncIterator()
        let entered: Void? = await iterator.next()
        #expect(entered != nil)
        await #expect(throws: KoofrRESTFailure.busy) { try await session.openRoot() }
        await session.disconnect()
        await #expect(throws: CancellationError.self) { try await opening.value }
        await #expect(throws: KoofrRESTFailure.closed) { try await session.openRoot() }
        #expect(await wire.consumedExactly)
    }
}

private extension KoofrRESTTests {
    static let email = "generated@example.test"
    static let password = "generated-application-password"
    static let user = Step("/api/v2/user", #"{"id":"user-a","email":"generated@example.test"}"#)
    static let primary = #"{"id":"mount-main","type":"device","origin":"generated-native-origin","owner":{"id":"user-a"},"isPrimary":true,"online":true,"isShared":false,"permissions":{"READ":true,"OWNER":true}}"#
    static let external = #"{"id":"mount-external","type":"device","origin":"generated-external-origin","owner":{"id":"user-a"},"isPrimary":false,"online":true,"isShared":false,"permissions":{"READ":true,"OWNER":true}}"#
    static let mountPath = "/api/v2/mounts/mount-main"
    static let childName = "Designs + #50%"
    static let encodedChild = "%2FDesigns%20%2B%20%2350%25"
    static let rootFiles = #"{"name":"\#(childName)","type":"dir","modified":1000}"#
    static let childFiles = #"{"name":"Notes.txt","type":"file","modified":1200,"size":12}"#
    static let childInfo = Step(mountPath + "/files/info", rootFiles, encodedPath: encodedChild)
    static let updatedInfo = Step(mountPath + "/files/info",
                                  rootFiles.replacingOccurrences(of: "1000", with: "2000"), encodedPath: encodedChild)
    static let begin = [user, mounts(), Step(mountPath, primary)]
    static let end = [user, mounts()]

    static func mounts(_ contents: String = external + "," + primary) -> Step {
        .init("/api/v2/mounts", #"{"mounts":[\#(contents)]}"#)
    }

    static func withStorage(_ fields: String, in mount: String) -> String {
        fields.isEmpty ? mount : String(mount.dropLast()) + "," + fields + "}"
    }

    static func list(_ files: String, in path: String = "%2F") -> Step {
        .init(mountPath + "/files/list", #"{"files":[\#(files)]}"#, encodedPath: path)
    }

    static func session(_ wire: Wire, allowingWrites: Bool = false, allowingFolders: Bool = false,
                        allowingEmptyFilesInFolders: Bool = false, allowingCopiesInFolders: Bool = false,
                        allowingOriginalTextSave: Bool = false, allowingFolderTextSave: Bool = false,
                        allowingFileRename: Bool = false, allowingRenameInFolders: Bool = false,
                        allowingFileMove: Bool = false) throws -> KoofrRESTSession {
        try KoofrRESTSession(email: email, appPassword: password, permittingNewFiles: allowingWrites, permittingNewFolders: allowingFolders,
            permittingNewFilesInFolders: allowingEmptyFilesInFolders, permittingFileCopiesInFolders: allowingCopiesInFolders,
            permittingOriginalTextSave: allowingOriginalTextSave, permittingOriginalTextSaveInFolders: allowingFolderTextSave,
            permittingFileRename: allowingFileRename, permittingFileRenameInFolders: allowingRenameInFolders,
            permittingFileMove: allowingFileMove,
            generatedDownloadRequest: { request, limit in
                let (status, body) = try await wire.send(request, limit: limit)
                return (status, [:], body)
            })
    }

    static func opener(_ wire: Wire) -> @MainActor @Sendable (String, String, Bool, Bool, Bool, Bool, Bool, Bool, Bool, Bool, Bool) throws -> KoofrRESTSession {
        { email, password, allowsWrites, allowsFolders, allowsEmptyFiles, allowsCopies, allowsOriginalTextSave, allowsFolderTextSave,
          allowsFileRename, allowsRenameInFolders, allowsMove in
            guard email == Self.email, password == Self.password else { throw KoofrRESTFailure.invalidGrant }
            return try Self.session(wire, allowingWrites: allowsWrites, allowingFolders: allowsFolders,
                allowingEmptyFilesInFolders: allowsEmptyFiles, allowingCopiesInFolders: allowsCopies,
                allowingOriginalTextSave: allowsOriginalTextSave, allowingFolderTextSave: allowsFolderTextSave,
                allowingFileRename: allowsFileRename, allowingRenameInFolders: allowsRenameInFolders, allowingFileMove: allowsMove)
        }
    }

    struct Step: Sendable {
        let route: String
        let data: Data
        let encodedPath: String?
        let status: Int

        init(_ route: String, _ body: String, encodedPath: String? = nil, status: Int = 200) {
            self.route = route
            self.data = Data(body.utf8)
            self.encodedPath = encodedPath
            self.status = status
        }
    }

    actor Wire {
        private enum Failure: Error { case invalidRequest }
        private var steps: ArraySlice<Step>
        private var mismatched = false
        var consumedExactly: Bool { steps.isEmpty && !mismatched }

        init(_ steps: [Step]) { self.steps = steps[...] }

        func send(_ request: URLRequest, limit: Int) throws -> (Int, Data) {
            let authorization = "Basic " + Data((KoofrRESTTests.email + ":" + KoofrRESTTests.password).utf8)
                .base64EncodedString()
            guard let step = steps.popFirst(), let url = request.url,
                  let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  parts.scheme == "https", parts.host == "app.koofr.net",
                  parts.port == nil, parts.user == nil, parts.password == nil, parts.fragment == nil,
                  parts.path == step.route, parts.percentEncodedQuery == step.encodedPath.map({ "path=" + $0 }),
                  request.httpMethod == "GET", request.httpBody == nil, request.httpBodyStream == nil,
                  request.value(forHTTPHeaderField: "Accept") == "application/json",
                  request.value(forHTTPHeaderField: "Authorization") == authorization,
                  (1...(192 << 10)).contains(limit)
            else {
                mismatched = true
                throw Failure.invalidRequest
            }
            return (step.status, step.data)
        }
    }
}
#endif
