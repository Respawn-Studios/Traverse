import Foundation
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import CloudStorage
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import LocalStorage
import Testing

#if DEBUG
@Suite struct PCloudRESTSavedConnectionTests {
    @Test func namedSlotsStayIndependentAndStaleManagementRefuses() async throws {
        let keychain = GeneratedLoginKeychain()
        let writer = PCloudRESTSavedConnection(backend: keychain)
        let home = try await writer.remember(Self.home, nickname: "  Home  ")
        let work = try await writer.remember(Self.work, nickname: "Work")
        let other = try await writer.remember(Self.home, nickname: "Same account, separate slot")
        let vault = PCloudRESTSavedConnection(backend: keychain)

        let rows = try await vault.savedShortcuts()
        #expect(Set(rows.map(\.id)) == Set([home.id, work.id, other.id]))
        #expect(home.nickname == "Home")
        #expect(Mirror(reflecting: home).children.isEmpty && Mirror(reflecting: Self.home).children.isEmpty)
        #expect(keychain.credentialReadCount == 0)

        let updated = try await vault.rename(home, to: "Renamed")
        #expect(updated.id == home.id && updated != home && updated.nickname == "Renamed")
        let reads = keychain.credentialReadCount
        await #expect(throws: PCloudRESTSavedConnection.Failure.missing) { try await writer.rename(home, to: "Stale") }
        await #expect(throws: PCloudRESTSavedConnection.Failure.missing) { try await writer.forget(matching: home) }
        let notOpened = Wire(grant: Self.home, steps: [])
        await #expect(throws: PCloudRESTSavedConnection.Failure.missing) {
            try await writer.reconnect(home, generatedRequest: { try await notOpened.send($0, $1) })
        }
        #expect(await notOpened.count == 0)
        #expect(keychain.credentialReadCount == reads)

        try await writer.forget(matching: updated)
        let remaining = try await vault.savedShortcuts()
        #expect(Set(remaining.map(\.id)) == Set([work.id, other.id]))
        let workWire = Wire(grant: Self.work, steps: [.user(Self.work.userID), .root])
        let opened = try await vault.reconnect(work, generatedRequest: { try await workWire.send($0, $1) })
        #expect(opened.page.location.isRoot && !opened.page.canOfferFolderCreation)
        #expect(await workWire.remaining == 0)
        await opened.session.disconnect()
    }

    @Test func rememberingChecksTheLivePageAndColdReconnectStartsBrowseOnly() async throws {
        let keychain = GeneratedLoginKeychain()
        let vault = PCloudRESTSavedConnection(backend: keychain)
        let grant = Self.home
        let firstWire = Wire(grant: grant, steps: [.user(grant.userID), .root, .user(grant.userID)])
        let manual = try PCloudRESTSession(grant: grant, allowingFolderCreation: true, generatedRequest: { try await firstWire.send($0, $1) })
        let page = try await manual.openRoot()
        #expect(page.canOfferFolderCreation)
        let otherWire = Wire(grant: grant, steps: [.user(grant.userID), .root])
        let other = try PCloudRESTSession(grant: grant, generatedRequest: { try await otherWire.send($0, $1) })
        let foreignPage = try await other.openRoot()
        await #expect(throws: PCloudRESTFailure.changed) {
            try await manual.rememberConnection(in: vault, from: foreignPage, nickname: "Wrong tab")
        }
        #expect(try await vault.savedShortcuts().isEmpty)

        let shortcut = try await manual.rememberConnection(in: vault, from: page, nickname: "Saved on this Mac")
        await #expect(throws: PCloudRESTFailure.changed) {
            try await manual.rememberConnection(in: vault, from: page, nickname: "Second save")
        }
        #expect(await firstWire.remaining == 0)

        let cold = PCloudRESTSavedConnection(backend: keychain)
        let coldWire = Wire(grant: grant, steps: [.user(grant.userID), .root])
        let opened = try await cold.reconnect(shortcut, generatedRequest: { try await coldWire.send($0, $1) })
        #expect(opened.session !== manual && opened.page.id != page.id)
        #expect(opened.page.location.connectionID != page.location.connectionID)
        #expect(opened.page.location.isRoot && !opened.page.canOfferFolderCreation)
        #expect(Mirror(reflecting: opened).children.isEmpty && Mirror(reflecting: opened.session).children.isEmpty)
        await #expect(throws: PCloudRESTFolderCreateFailure.unavailable) {
            try await opened.session.prepareFolderCreation(named: "No writes", in: opened.page)
        }
        await #expect(throws: PCloudRESTFailure.changed) {
            try await opened.session.rememberConnection(in: cold, from: opened.page, nickname: "No second slot")
        }
        #expect(await coldWire.remaining == 0)
        #expect(try await cold.savedShortcuts() == [shortcut])
        await opened.session.disconnect()
        await manual.disconnect()
        await other.disconnect()
    }

    @Test func wrongAccountOrDeniedTokenDoesNotReachTheRootOrRewriteTheSlot() async throws {
        let keychain = GeneratedLoginKeychain()
        let vault = PCloudRESTSavedConnection(backend: keychain)
        let shortcut = try await vault.remember(Self.home, nickname: "Work")
        let mismatched = Wire(grant: Self.home, steps: [.user(Self.home.userID + 1)])
        await #expect(throws: PCloudRESTFailure.changed) {
            try await vault.reconnect(shortcut, generatedRequest: { try await mismatched.send($0, $1) })
        }
        let denied = Wire(grant: Self.home, steps: [.init("/userinfo", #"{"result":2003}"#)])
        await #expect(throws: PCloudRESTFailure.accessDenied) {
            try await vault.reconnect(shortcut, generatedRequest: { try await denied.send($0, $1) })
        }
        #expect(await mismatched.count == 1)
        #expect(await denied.count == 1)
        #expect(try await vault.savedShortcuts() == [shortcut])
    }

    @Test func remembersExplicitCreationConsentAndRechecksCurrentPermission() async throws {
        let keychain = GeneratedLoginKeychain()
        let vault = PCloudRESTSavedConnection(backend: keychain)
        let grant = Self.home
        let earlier = try await vault.remember(grant, nickname: "Earlier browse-only connection")
        let manualWire = Wire(grant: grant, steps: [.user(grant.userID), .root, .user(grant.userID)])
        let manual = try PCloudRESTSession(grant: grant, allowingFolderCreation: true, allowingFileUpload: true,
            generatedRequest: { try await manualWire.send($0, $1) })
        let page = try await manual.openRoot()
        let shortcut = try await manual.rememberConnection(in: vault, from: page, nickname: "For new copies", retainingWriteAccess: true)
        let cold = PCloudRESTSavedConnection(backend: keychain)
        let rename = try await cold.rename(shortcut, to: "Copy destination")
        let reads = keychain.credentialReadCount
        let selected = try await cold.savedShortcuts()
        #expect(Set(selected.map(\.id)) == [earlier.id, rename.id] && keychain.credentialReadCount == reads)
        let reopenedWire = Wire(grant: grant, steps: [.user(grant.userID), .root])
        let reopened = try await cold.reconnect(rename, generatedRequest: { try await reopenedWire.send($0, $1) })
        #expect(reopened.page.canOfferFolderCreation && reopened.page.canOfferFileUpload)
        #expect(reopened.page.location.connectionID != page.location.connectionID)
        let browsingWire = Wire(grant: grant, steps: [.user(grant.userID), .root])
        let browseOnly = try await cold.reconnect(earlier, generatedRequest: { try await browsingWire.send($0, $1) })
        #expect(!browseOnly.page.canOfferFolderCreation && !browseOnly.page.canOfferFileUpload)
        await #expect(throws: PCloudRESTFailure.changed) {
            try await browseOnly.session.rememberConnection(in: cold, from: browseOnly.page, retainingWriteAccess: true)
        }
        let refusal = Self.rootReply.replacingOccurrences(of: #""cancreate":true"#, with: #""cancreate":false"#)
        let changedPermissionWire = Wire(grant: grant, steps: [.user(grant.userID), .init("/listfolder", refusal)])
        let restrained = try await cold.reconnect(rename, generatedRequest: { try await changedPermissionWire.send($0, $1) })
        #expect(!restrained.page.canOfferFolderCreation && !restrained.page.canOfferFileUpload)
        await reopened.session.disconnect()
        await browseOnly.session.disconnect()
        await restrained.session.disconnect()
        await manual.disconnect()
    }

    @Test func remembersTrashOnlyWhenExplicitlyEnabledAndRetained() async throws {
        let keychain = GeneratedLoginKeychain()
        let vault = PCloudRESTSavedConnection(backend: keychain)
        let grant = Self.home
        let earlier = try await vault.remember(grant, nickname: "Existing upload connection", permitsCreation: true,
                                               permitsNestedLocalUploads: true)
        let earlierWire = Wire(grant: grant, steps: [.user(grant.userID), .root])
        let existing = try await vault.reconnect(earlier, generatedRequest: { try await earlierWire.send($0, $1) })
        #expect(existing.page.canUploadLocalFiles && !existing.page.canOfferFileTrash)
        await #expect(throws: PCloudRESTFailure.changed) {
            try await existing.session.rememberConnection(in: vault, from: existing.page, retainingFileTrash: true)
        }

        let wire = Wire(grant: grant, steps: [.user(grant.userID), .root, .user(grant.userID)])
        let original = try PCloudRESTSession(grant: grant, allowingFileTrash: true,
            generatedRequest: { try await wire.send($0, $1) })
        let page = try await original.openRoot()
        let shortcut = try await original.rememberConnection(in: vault, from: page, retainingFileTrash: true)
        let reconnectWire = Wire(grant: grant, steps: [.user(grant.userID), .root])
        let cold = try await vault.reconnect(shortcut, generatedRequest: { try await reconnectWire.send($0, $1) })
        #expect(cold.page.canOfferFileTrash && !cold.page.canOfferFileUpload && !cold.page.canOfferFolderCreation)
        #expect(await wire.remaining == 0)
        #expect(await reconnectWire.remaining == 0)
    }

    @Test(arguments: [false, true])
    func exactSlotMustSurviveTheProviderRead(forgetting: Bool) async throws {
        let keychain = GeneratedLoginKeychain()
        let vault = PCloudRESTSavedConnection(backend: keychain)
        let editor = PCloudRESTSavedConnection(backend: keychain)
        let shortcut = try await vault.remember(Self.home, nickname: "Original")
        let whileReading = Step("/listfolder", Self.rootReply, beforeReply: {
            if forgetting { try await editor.forget(matching: shortcut) }
            else { try await editor.rename(shortcut, to: "Renamed during reconnect") }
        })
        let wire = Wire(grant: Self.home, steps: [.user(Self.home.userID), whileReading])
        await #expect(throws: PCloudRESTSavedConnection.Failure.missing) {
            try await vault.reconnect(shortcut, generatedRequest: { try await wire.send($0, $1) })
        }
        #expect(await wire.remaining == 0)
        let current = try await vault.savedShortcuts()
        if forgetting { #expect(current.isEmpty) }
        else { #expect(current.count == 1 && current.first?.nickname == "Renamed during reconnect") }
    }

    @Test func invalidVersionRegionIdentityOrBearerCannotReachTheProvider() async throws {
        let keychain = GeneratedLoginKeychain()
        let vault = PCloudRESTSavedConnection(backend: keychain)
        await #expect(throws: PCloudRESTSavedConnection.Failure.unavailable) {
            try await vault.remember(.init(userID: 0, region: .europe, token: Self.home.token), nickname: nil)
        }
        let selected = try await vault.remember(Self.home, nickname: "Corrupt-record fixture")
        let service = "com.respawnstudios.traverse.development.pcloud-rest.v1.connections"
        let item = try keychain.readBinding(service: service, id: selected.id)
        let malformed = [
            #"{"version":2,"regionID":2,"userID":17,"token":"generated-pcloud-home"}"#,
            #"{"version":2,"regionID":2,"userID":17,"token":"generated-pcloud-home","permitsCreation":false}"#,
            #"{"version":1,"regionID":2,"userID":17,"token":"generated-pcloud-home","permitsCreation":true}"#,
            #"{"version":3,"regionID":2,"userID":17,"token":"generated-pcloud-home","permitsCreation":true}"#,
            #"{"version":2,"regionID":2,"userID":17,"token":"generated-pcloud-home","permitsCreation":true,"permitsNestedLocalUploads":true}"#,
            #"{"version":3,"regionID":2,"userID":17,"token":"generated-pcloud-home","permitsNestedLocalUploads":true}"#,
            #"{"version":1,"regionID":3,"userID":17,"token":"generated-pcloud-home"}"#,
            #"{"version":1,"regionID":2,"userID":0,"token":"generated-pcloud-home"}"#,
            #"{"version":1,"regionID":2,"userID":17,"token":"generated\ninvalid"}"#,
            String(repeating: "x", count: (2 << 10) + 1)
        ]
        let wire = Wire(grant: Self.home, steps: [])
        for bad in malformed {
            try keychain.writeVersioned(service: service, item: item, replacing: item, bytes: Data(bad.utf8), label: "pCloud fixture")
            await #expect(throws: PCloudRESTSavedConnection.Failure.unavailable) {
                try await vault.reconnect(selected, generatedRequest: { try await wire.send($0, $1) })
            }
        }
        #expect(await wire.count == 0)
        let reads = keychain.credentialReadCount
        try await vault.forget(matching: selected)
        #expect(keychain.credentialReadCount == reads)
        #expect(try await vault.savedShortcuts().isEmpty)
    }
}

private extension PCloudRESTSavedConnectionTests {
    static let home = PCloudRESTGrant(userID: 17, region: .europe, token: "generated-pcloud-home")
    static let work = PCloudRESTGrant(userID: 17, region: .unitedStates, token: "generated-pcloud-work")
    static let rootReply = #"{"result":0,"metadata":{"folderid":0,"id":"d0","name":"/","isfolder":true,"ismine":true,"isshared":false,"cancreate":true,"modified":"Thu, 19 Sep 2013 07:31:46 +0000","contents":[]}}"#

    struct Step: Sendable {
        let path: String
        let reply: String
        let beforeReply: (@Sendable () async throws -> Void)?

        init(_ path: String, _ reply: String, beforeReply: (@Sendable () async throws -> Void)? = nil) {
            self.path = path
            self.reply = reply
            self.beforeReply = beforeReply
        }

        static func user(_ id: UInt64) -> Step {
            .init("/userinfo", #"{"result":0,"userid":\#(id)}"#)
        }

        static let root = Step("/listfolder", PCloudRESTSavedConnectionTests.rootReply)
    }

    actor Wire {
        private var steps: [Step]
        private let grant: PCloudRESTGrant
        private(set) var count = 0
        var remaining: Int { steps.count }

        init(grant: PCloudRESTGrant, steps: [Step]) {
            self.grant = grant
            self.steps = steps
        }

        func send(_ request: URLRequest, _ limit: Int) async throws -> (Int, Data) {
            count += 1
            let step = try #require(steps.first)
            steps.removeFirst()
            let address = try #require(request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) })
            let host = grant.region == .unitedStates ? "api.pcloud.com" : "eapi.pcloud.com"
            let hasExpectedAuthorization = request.value(forHTTPHeaderField: "Authorization") == "Bearer " + grant.token
            #expect(address.scheme == "https" && address.host == host && address.path == step.path)
            #expect(address.percentEncodedQuery == (step.path == "/listfolder" ? "folderid=0&noshares=1" : nil))
            #expect(hasExpectedAuthorization && request.httpMethod == "GET" && request.httpBody == nil)
            #expect(limit == (step.path == "/userinfo" ? (16 << 10) : (192 << 10)))
            try await step.beforeReply?()
            return (200, Data(step.reply.utf8))
        }
    }
}
#endif
