import Foundation
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import CloudStorage
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import LocalStorage
import Testing

#if DEBUG
@Suite struct KDriveRESTTests {
    @Test func readsExplicitDriveRootAndOpensTheCheckedFolder() async throws {
        let wire = Script(Self.connection + [
            Self.root, Self.root, Self.children(in: 1, [Self.folder]), Self.root,
            Self.folderInfo, Self.root, Self.folderInfo, Self.children(in: 40, [Self.file]), Self.root, Self.folderInfo,
            Self.root, Self.children(in: 1, [Self.folder]), Self.root
        ])
        let session = Self.session(wire)
        let page = try await session.connect(token: Self.token, driveID: 88)
        #expect(page.account.userID == 17 && page.account.organizationID == 27 && page.driveID == 88)
        #expect(page.trail.map(\.id) == [1])
        #expect(page.items.count == 1 && page.items.first?.isFolder == true && !page.hasMore)
        await #expect(throws: KDriveRESTFailure.changed) { try await session.openFolder(999, in: page) }
        let open = try await session.openFolder(40, in: page)
        #expect(open.connectionID == page.connectionID && open.trail.map(\.id) == [1, 40])
        #expect(open.items.first?.id == 51 && open.items.first?.byteCount == 12 && open.items.first?.isFolder == false)
        await #expect(throws: KDriveRESTFailure.changed) { try await session.refresh(page) }
        let root = try await session.openParent(in: open)
        #expect(root.trail.map(\.id) == [1] && root.id != page.id)
        await session.disconnect()
        await #expect(throws: KDriveRESTFailure.changed) { try await session.refresh(root) }
        #expect(await wire.remaining == 0)
    }

    @Test func usesOnlyTheCurrentListingCursorAndKeepsContinuationPagesPartial() async throws {
        let secondFile = Self.file.replacingOccurrences(of: #""parent_id":40"#, with: #""parent_id":1"#)
        let wire = Script(Self.connection + [
            Self.root, Self.root, Self.children(in: 1, [Self.folder], hasMore: true), Self.root,
            Self.root, Self.children(in: 1, [secondFile], hasMore: true, after: "generated-cursor"),
            Self.root, Self.children(in: 1, [secondFile], after: "generated-cursor"), Self.root
        ])
        let session = Self.session(wire)
        let page = try await session.connect(token: Self.token, driveID: 88)
        #expect(page.hasMore && page.isFirstPage && !page.isCompleteListing && page.items.map(\.id) == [40])
        await #expect(throws: KDriveRESTFailure.unexpectedReply) { try await session.nextPage(in: page) }
        let continued = try await session.nextPage(in: page)
        #expect(!continued.isFirstPage && !continued.hasMore && !continued.isCompleteListing)
        #expect(continued.items.map(\.id) == [51] && continued.location == page.location)
        await #expect(throws: KDriveRESTFailure.changed) { try await session.nextPage(in: page) }
        #expect(await wire.remaining == 0)
    }

    enum TrashReply: CaseIterable, Sendable {
        case privateRows, empty, wrongDrive, changedAccount, duplicateItem, repeatedCursor, capped, retired
    }

    @Test(arguments: TrashReply.allCases)
    func trashReadsOnlyBoundedMetadataForTheConnectedDrive(_ reply: TrashReply) async throws {
        let file = Self.trashed(61, "Earlier report.txt", deleted: 1_795_000_100)
        let folder = Self.trashed(62, "Older folder", type: "dir", deleted: 1_795_000_050)
        let shared = Self.trashed(63, "Team report", visibility: "is_in_team_space_folder")
        let inherited = Self.trashed(64, "Inside a deleted folder", status: "trash_inherited")
        var calls: [Step] = []
        switch reply {
        case .privateRows:
            calls += Self.connection
            calls.append(Self.trash([file, shared], next: "trash-next"))
            calls.append(Self.trash([folder, inherited], after: "trash-next"))
            calls += Self.connection
        case .empty:
            calls += Self.connection
            calls.append(Self.trash([]))
            calls += Self.connection
        case .wrongDrive:
            calls += Self.connection
            calls.append(Self.trash([Self.trashed(61, "Wrong drive", drive: 89)]))
        case .changedAccount:
            calls += Self.connection
            calls.append(Self.trash([file]))
            calls.append(Self.savedProfile(userID: 18))
        case .duplicateItem:
            calls += Self.connection
            calls.append(Self.trash([file], next: "trash-next"))
            calls.append(Self.trash([file], after: "trash-next"))
        case .repeatedCursor:
            calls += Self.connection
            calls.append(Self.trash([file], next: "trash-next"))
            calls.append(Self.trash([folder], after: "trash-next", next: "trash-next"))
        case .capped:
            calls += Self.connection
            for index in 0..<4 {
                calls.append(Self.trash(
                    [Self.trashed(Int64(61 + index), "Item \(index)")],
                    after: index == 0 ? nil : "page-\(index)",
                    next: "page-\(index + 1)"
                ))
            }
            calls += Self.connection
        case .retired:
            break
        }
        let wire = Script(Self.checkedRoot() + calls)
        let session = Self.session(wire)
        let root = try await session.connect(token: Self.token, driveID: 88)
        #expect(!root.canOfferNewFiles && !root.permitsOriginalTextSave)
        let read: @Sendable () async throws -> KDriveRESTTrashReport = {
            try await session.readTrash(in: root) { reply != .retired }
        }
        switch reply {
        case .privateRows:
            let report = try await read()
            #expect(report.items.map(\.name) == ["Earlier report.txt", "Older folder"])
            #expect(report.items.map(\.isFolder) == [false, true])
            #expect(report.items.map(\.byteCount) == [12, nil])
            #expect(report.items.first?.deletedAt == Date(timeIntervalSince1970: 1_795_000_100))
            #expect(report.withheldItems == 2 && !report.hasMore)
        case .empty, .capped:
            let report = try await read()
            #expect(report.items.count == (reply == .empty ? 0 : 4))
            #expect(report.withheldItems == 0 && report.hasMore == (reply == .capped))
        case .changedAccount, .retired:
            await #expect(throws: KDriveRESTFailure.changed) { try await read() }
        case .wrongDrive, .duplicateItem, .repeatedCursor:
            await #expect(throws: KDriveRESTFailure.unexpectedReply) { try await read() }
        }
        #expect(await wire.remaining == 0)
    }

    enum Mismatch: CaseIterable, Sendable { case noProfileScope, wrongDrive, wrongRoot, wrongChildParent, rootRenamedDuringListing }

    @Test(arguments: Mismatch.allCases)
    func rejectsAnUnboundAccountDriveOrListing(_ mismatch: Mismatch) async throws {
        let steps: [Step] = switch mismatch {
        case .noProfileScope: [.init("/2/profile", #"{"result":"error"}"#, status: 403)]
        case .wrongDrive: [Self.profile, .init("/2/drive/88", Self.driveJSON.replacingOccurrences(of: #""id":88"#, with: #""id":89"#))]
        case .wrongRoot:
            Self.connection + [.init("/3/drive/88/files/1",
                Self.packet(Self.rootItem.replacingOccurrences(of: "is_root", with: "is_private_space")), query: ["with": "capabilities"])]
        case .wrongChildParent:
            Self.connection + [Self.root, Self.root, Self.children(in: 1, [Self.folder.replacingOccurrences(of: #""parent_id":1"#, with: #""parent_id":2"#)])]
        case .rootRenamedDuringListing:
            Self.connection + [Self.root, Self.root, Self.children(in: 1, [Self.folder]),
                .init("/3/drive/88/files/1", Self.packet(Self.rootItem.replacingOccurrences(of: #""Root""#, with: #""Changed""#)),
                      query: ["with": "capabilities"])]
        }
        let wire = Script(steps)
        let expected: KDriveRESTFailure = mismatch == .noProfileScope ? .accessDenied : .changed
        await #expect(throws: expected) {
            try await Self.session(wire).connect(token: Self.token, driveID: 88)
        }
        #expect(await wire.remaining == 0)
    }

    @Test func remembersACheckedManualSessionAndReopensItBrowseOnly() async throws {
        let vault = KDriveSavedConnection(backend: GeneratedLoginKeychain())
        let manualProfile = Self.savedProfile(label: #""Manual Account""#)
        let manual = Script(Self.checkedRoot(profile: manualProfile) + [manualProfile, .init("/2/drive/88", Self.driveJSON)])
        let writer = Self.session(manual)
        let original = try await writer.connect(token: Self.token, driveID: 88, permittingOriginalTextSave: true)
        #expect(original.permitsOriginalTextSave && original.accountLabel == "Manual Account")
        await #expect(throws: KDriveRESTFailure.changed) {
            try await writer.rememberConnection(in: vault, from: original, permittingFileCopies: true)
        }
        let shortcut = try await writer.rememberConnection(in: vault, from: original, nickname: "Desk")
        #expect(shortcut.nickname == "Desk")
        await #expect(throws: KDriveRESTFailure.changed) {
            try await writer.rememberConnection(in: vault, from: original)
        }
        #expect(await manual.remaining == 0)
        await writer.disconnect()

        let freshProfile = Self.savedProfile(label: #""  Renamed Account  ""#)
        let wire = Script(Self.checkedRoot(profile: freshProfile) + [
            Self.folderInfo, Self.root, Self.folderInfo, Self.children(in: 40, [Self.file]), Self.root, Self.folderInfo
        ])
        let reader = Self.session(wire)
        let root = try await reader.connectSaved(shortcut, from: vault)
        #expect(root.account == original.account && root.connectionID != original.connectionID)
        #expect(root.accountLabel == "Renamed Account" && !root.permitsOriginalTextSave)
        let page = try await reader.openFolder(40, in: root)
        #expect(page.accountLabel == root.accountLabel && !page.canOfferOriginalTextDraft && !page.canOfferNewFiles)
        let file = try #require(page.items.first)
        #expect(file.canOfferTextDraft)
        await #expect(throws: KDriveRESTTextSaveFailure.unavailable) {
            try await reader.readOriginalTextDraft(file, in: page)
        }
        await #expect(throws: KDriveRESTFailure.changed) {
            try await reader.rememberConnection(in: vault, from: page)
        }
        #expect(try await vault.savedShortcuts() == [shortcut])
        #expect(await wire.remaining == 0)
    }

    @Test func reopensOnlyTheExplicitCreationPermissionForTheCheckedSavedAccount() async throws {
        let keychain = GeneratedLoginKeychain()
        let vault = KDriveSavedConnection(backend: keychain)
        let manual = Script(Self.checkedRoot() + Self.connection)
        let writer = Self.session(manual)
        let original = try await writer.connect(token: Self.token, driveID: 88,
            permittingOriginalTextSave: true, permittingFileCopies: true)
        let shortcut = try await writer.rememberConnection(in: vault, from: original, permittingFileCopies: true)
        #expect(await manual.remaining == 0)
        await writer.disconnect()

        let folder = Self.folder.replacingOccurrences(of: #""can_read":true"#, with: #""can_read":true,"can_create_directory":true"#)
        let observedFolder = Step("/3/drive/88/files/40", Self.packet(folder), query: ["with": "capabilities"])
        let wire = Script(Self.checkedRoot() + [observedFolder, Self.root, observedFolder,
            Self.children(in: 40, [Self.file]), Self.root, observedFolder])
        let reader = Self.session(wire)
        let reopened = try await reader.connectSaved(shortcut, from: KDriveSavedConnection(backend: keychain))
        let page = try await reader.openFolder(40, in: reopened)
        #expect(page.account == original.account && !reopened.canOfferNewFiles && page.canOfferNewFiles && page.canOfferNewFolders)
        #expect(!page.permitsOriginalTextSave && !page.canOfferOriginalTextDraft)
        #expect(await wire.remaining == 0)
    }

    enum SavedIdentityMismatch: CaseIterable, Sendable { case user, organization, drive }

    @Test(arguments: SavedIdentityMismatch.allCases)
    func refusesASavedIdentityMismatchBeforeReadingAnyDirectory(_ mismatch: SavedIdentityMismatch) async throws {
        let vault = KDriveSavedConnection(backend: GeneratedLoginKeychain())
        let shortcut = try await vault.remember(Self.savedGrant)
        let steps: [Step] = switch mismatch {
        case .user:
            [Self.savedProfile(userID: 18)]
        case .organization:
            [Self.profile, .init("/2/drive/88", Self.driveJSON.replacingOccurrences(of: #""account_id":27"#, with: #""account_id":28"#))]
        case .drive:
            [Self.profile, .init("/2/drive/88", Self.driveJSON.replacingOccurrences(of: #""id":88"#, with: #""id":89"#))]
        }
        let wire = Script(steps)
        await #expect(throws: KDriveRESTFailure.changed) {
            try await Self.session(wire).connectSaved(shortcut, from: vault)
        }
        #expect(await wire.remaining == 0)
    }

    @Test func staleShortcutRefusesBeforeTheBearerOrProviderIsRead() async throws {
        let keychain = GeneratedLoginKeychain()
        let vault = KDriveSavedConnection(backend: keychain)
        let stale = try await vault.remember(Self.savedGrant)
        let replacement = try await vault.rename(stale, to: "Replacement")
        let reads = keychain.credentialReadCount
        await #expect(throws: KDriveSavedConnection.Failure.missing) {
            try await Self.session(Script([])).connectSaved(stale, from: vault)
        }
        #expect(keychain.credentialReadCount == reads)
        #expect(try await vault.savedShortcuts() == [replacement])
    }

    enum SavedListingChange: CaseIterable, Sendable { case forget, relabel }

    @Test(arguments: SavedListingChange.allCases)
    func noPageIsInstalledWhenTheExactShortcutChangesDuringListing(_ change: SavedListingChange) async throws {
        let vault = KDriveSavedConnection(backend: GeneratedLoginKeychain())
        let abandoned = try await vault.remember(Self.savedGrant)
        let wire = Script(Self.checkedRoot())
        let session = Self.session(wire) { request in
            guard request.url?.path == "/3/drive/88/files/1/files" else { return }
            switch change {
            case .forget: try await vault.forget(matching: abandoned)
            case .relabel: _ = try await vault.rename(abandoned, to: "New label")
            }
        }
        await #expect(throws: KDriveSavedConnection.Failure.missing) {
            try await session.connectSaved(abandoned, from: vault)
        }
        #expect(await wire.remaining == 0)
        // A partially installed session would return busy before reading this shortcut.
        await #expect(throws: KDriveSavedConnection.Failure.missing) {
            try await session.connectSaved(abandoned, from: vault)
        }
        let remaining = try await vault.savedShortcuts()
        #expect(remaining.count == (change == .forget ? 0 : 1))
        if change == .relabel {
            #expect(remaining.first?.id == abandoned.id && remaining.first?.nickname == "New label")
        }
    }

    @Test func remembersNeitherAStalePageNorAChangedManualAccount() async throws {
        let vault = KDriveSavedConnection(backend: GeneratedLoginKeychain())
        let wire = Script(Self.checkedRoot() + [Self.root, Self.children(in: 1, [Self.folder]), Self.root, Self.savedProfile(userID: 18)])
        let session = Self.session(wire)
        let old = try await session.connect(token: Self.token, driveID: 88)
        let fresh = try await session.refresh(old)
        await #expect(throws: KDriveRESTFailure.changed) {
            try await session.rememberConnection(in: vault, from: old)
        }
        await #expect(throws: KDriveRESTFailure.changed) {
            try await session.rememberConnection(in: vault, from: fresh)
        }
        #expect(try await vault.savedShortcuts().isEmpty)
        #expect(await wire.remaining == 0)
    }

    enum QuotaReply: CaseIterable, Sendable { case changedUsage, overQuota, malformed, otherAccount }

    @Test(arguments: QuotaReply.allCases)
    func storageUsesOnlyReportedBytesForTheSameDriveAndAccount(_ reply: QuotaReply) async throws {
        let original = Self.driveJSON.replacingOccurrences(of: #""is_locked":false"#, with: #""is_locked":false,"size":1000,"used_size":250"#)
        let next: String = switch reply {
        case .overQuota: #""size":1000,"used_size":1100"#
        case .malformed: #""size":1000,"used_size":"350""#
        default: #""size":1000,"used_size":350"#
        }
        let refreshed = Self.driveJSON.replacingOccurrences(of: #""is_locked":false"#, with: #""is_locked":false,"# + next)
        let quotaSteps: [Step] = reply == .otherAccount ? [Self.savedProfile(userID: 18)]
            : [Self.profile, .init("/2/drive/88", refreshed)]
        let wire = Script(Self.checkedRoot(drive: original) + quotaSteps)
        let session = Self.session(wire)
        let page = try await session.connect(token: Self.token, driveID: 88)
        #expect(page.storageUsage == .init(usedBytes: 250, limitBytes: 1000))
        if reply == .otherAccount {
            await #expect(throws: KDriveRESTFailure.changed) { try await session.readStorageUsage(in: page) }
        } else {
            let report = try await session.readStorageUsage(in: page)
            switch reply {
            case .changedUsage: #expect(report == .init(usedBytes: 350, limitBytes: 1000))
            case .overQuota: #expect(report == .init(usedBytes: 1100, limitBytes: 1000))
            case .malformed: #expect(report == nil)
            case .otherAccount: break
            }
        }
        #expect(await wire.remaining == 0)
    }

    private static let savedGrant = KDriveSavedGrant(account: .init(userID: 17, organizationID: 27, driveID: 88), token: token)

    private static func savedProfile(userID: Int64 = 17, label: String = "null") -> Step {
        .init("/2/profile", #"{"result":"success","data":{"id":\#(userID),"display_name":\#(label)}}"#)
    }

    private static func checkedRoot(profile: Step = KDriveRESTTests.profile, drive: String = KDriveRESTTests.driveJSON) -> [Step] {
        [profile, .init("/2/drive/88", drive), root, root, children(in: 1, [folder]), root]
    }

    private static let token = "generated-kdrive-test-token"
    private static let profile = Step("/2/profile", #"{"result":"success","data":{"id":17}}"#)
    private static let driveJSON = #"{"result":"success","data":{"id":88,"name":"Generated Drive","account_id":27,"in_maintenance":false,"is_locked":false}}"#
    private static let connection = [profile, Step("/2/drive/88", driveJSON)]
    private static let rootItem = #"{"id":1,"drive_id":88,"parent_id":0,"name":"Root","type":"dir","status":null,"visibility":"is_root","capabilities":{"can_read":true}}"#
    private static let folder = #"{"id":40,"drive_id":88,"parent_id":1,"name":"Personal","type":"dir","status":"ok","visibility":"is_private_space","capabilities":{"can_read":true}}"#
    private static let file = #"{"id":51,"drive_id":88,"parent_id":40,"name":"Note.txt","type":"file","status":"ok","visibility":"is_in_private_space","size":12}"#
    private static let root = Step("/3/drive/88/files/1", packet(rootItem), query: ["with": "capabilities"])
    private static let folderInfo = Step("/3/drive/88/files/40", packet(folder), query: ["with": "capabilities"])

    private static func packet(_ item: String) -> String { #"{"result":"success","data":\#(item)}"# }

    private static func children(in parent: Int64, _ entries: [String], hasMore: Bool = false, after: String? = nil) -> Step {
        let cursor = hasMore ? #""generated-cursor""# : "null"
        let data = entries.joined(separator: ",")
        let body = #"{"result":"success","data":[\#(data)],"cursor":\#(cursor),"has_more":\#(hasMore),"response_at":1795000000}"#
        var query = ["limit": "64"]
        query["cursor"] = after
        return .init("/3/drive/88/files/\(parent)/files", body, query: query)
    }

    private static func trashed(_ id: Int64, _ name: String, type: String = "file", drive: Int64 = 88,
                                status: String = "trashed", visibility: String = "is_in_private_space", deleted: Int64? = nil) -> String {
        let size = type == "file" ? #", "size":12"# : ""
        let date = deleted.map { #", "deleted_at":\#($0)"# } ?? ""
        return #"{"id":\#(id),"drive_id":\#(drive),"parent_id":40,"name":"\#(name)","type":"\#(type)","status":"\#(status)","visibility":"\#(visibility)"\#(size)\#(date)}"#
    }

    private static func trash(_ entries: [String], after: String? = nil, next: String? = nil) -> Step {
        let cursor = next.map { "\"" + $0 + "\"" } ?? "null"
        let body = #"{"result":"success","data":[\#(entries.joined(separator: ","))],"cursor":\#(cursor),"has_more":\#(next != nil),"response_at":1795000000}"#
        var query = ["limit": "64", "order_by": "deleted_at", "order": "desc"]
        query["cursor"] = after
        return .init("/3/drive/88/trash", body, query: query)
    }

    private static func session(_ wire: Script, afterRequest: (@Sendable (URLRequest) async throws -> Void)? = nil)
        -> KDriveRESTSession {
        KDriveRESTSession(generatedRequest: { request, limit in
            let response = try await wire.send(request, limit: limit)
            try await afterRequest?(request)
            return response
        })
    }

    private struct Step: Sendable {
        let path: String
        let body: String
        let query: [String: String]
        let status: Int

        init(_ path: String, _ body: String, query: [String: String] = [:], status: Int = 200) {
            self.path = path
            self.body = body
            self.query = query
            self.status = status
        }
    }

    private actor Script {
        private var steps: [Step]
        var remaining: Int { steps.count }

        init(_ steps: [Step]) { self.steps = steps }

        func send(_ request: URLRequest, limit: Int) throws -> (Int, Data) {
            let step = try #require(steps.first)
            steps.removeFirst()
            let url = try #require(request.url)
            let address = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
            #expect(address.scheme == "https" && address.host == "api.infomaniak.com" && address.path == step.path)
            #expect(request.httpMethod == "GET" && request.httpBody == nil)
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(KDriveRESTTests.token)")
            #expect(request.value(forHTTPHeaderField: "Accept") == "application/json")
            #expect((address.queryItems ?? []).count == step.query.count)
            #expect((address.queryItems ?? []).allSatisfy { step.query[$0.name] == $0.value })
            let bytes = Data(step.body.utf8)
            #expect(bytes.count <= limit)
            return (step.status, bytes)
        }
    }
}
#endif
