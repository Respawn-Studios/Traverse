import Foundation
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import CloudStorage
@_spi(ApplicationOwnership) @testable import LocalStorage
import Testing

@Suite struct KDriveSavedConnectionTests {
    @Test func catalogueListsLabelsWithoutReadingTokensAndForgetsOnlyOneSlot() async throws {
        let keychain = GeneratedLoginKeychain()
        let vault = KDriveSavedConnection(backend: keychain)
        let home = try await vault.remember(Self.grant, nickname: "  Home  ")
        let work = try await vault.remember(.init(account: .init(userID: 17, organizationID: 32, driveID: 92),
                                                 token: "generated-kdrive-work-fixture"), nickname: "Work")
        let third = try await vault.remember(Self.grant, nickname: "Another login")
        let cold = KDriveSavedConnection(backend: keychain)
        let found = try await cold.savedShortcuts()
        #expect(Set(found.map(\.id)) == Set([home.id, work.id, third.id]))
        #expect(home.nickname == "Home")
        #expect(keychain.credentialReadCount == 0)

        let record = try await cold.load(matching: home)
        #expect(record.grant.account == Self.grant.account && record.grant.token == Self.grant.token)
        #expect(!String(reflecting: record.grant).contains(Self.grant.token))
        try await cold.requireCurrent(record)
        #expect(keychain.credentialReadCount == 1)
        try await cold.forget(matching: home)
        await #expect(throws: KDriveSavedConnection.Failure.missing) { try await cold.requireCurrent(record) }
        await #expect(throws: KDriveSavedConnection.Failure.missing) { try await cold.load(matching: home) }
        #expect(keychain.credentialReadCount == 1)
        let remaining = try await cold.savedShortcuts()
        #expect(Set(remaining.map(\.id)) == Set([work.id, third.id]))
    }

    @Test func replacedSlotRejectsOldPayloadReadRecheckAndForget() async throws {
        let keychain = GeneratedLoginKeychain()
        let vault = KDriveSavedConnection(backend: keychain)
        let old = try await vault.remember(Self.grant)
        let record = try await vault.load(matching: old)
        let updated = try await KDriveSavedConnection(backend: keychain).rename(old, to: "New label")
        let reads = keychain.credentialReadCount
        #expect(updated.id == old.id && updated != old && updated.nickname == "New label")
        await #expect(throws: KDriveSavedConnection.Failure.missing) { try await vault.load(matching: old) }
        await #expect(throws: KDriveSavedConnection.Failure.missing) { try await vault.requireCurrent(record) }
        await #expect(throws: KDriveSavedConnection.Failure.missing) { try await vault.forget(matching: old) }
        #expect(keychain.credentialReadCount == reads)
        #expect(try await vault.savedShortcuts() == [updated])
        let reloaded = try await vault.load(matching: updated)
        #expect(reloaded.grant.account == Self.grant.account)
        #expect(reloaded.grant.token == Self.grant.token)
    }

    @Test(arguments: [#""version":3"#, #""version":2"#, #""version":1,"permitsFileCopies":true"#])
    func refusesInvalidGrantsAndAnUnsupportedStoredPermission(_ flags: String) async throws {
        let keychain = GeneratedLoginKeychain()
        let vault = KDriveSavedConnection(backend: keychain)
        await #expect(throws: KDriveSavedConnection.Failure.unavailable) {
            try await vault.remember(.init(account: .init(userID: 17, organizationID: 0, driveID: 88), token: Self.grant.token))
        }
        await #expect(throws: KDriveSavedConnection.Failure.unavailable) {
            try await vault.remember(.init(account: Self.grant.account, token: Self.grant.token + "\n"))
        }
        #expect(try await vault.savedShortcuts().isEmpty)

        let valid = try await vault.remember(Self.grant)
        let service = "com.respawnstudios.traverse.development.kdrive-api.v1.connections"
        let item = try keychain.readBinding(service: service, id: valid.id)
        let unknown = Data(#"{\#(flags),"userID":17,"organizationID":27,"driveID":88,"token":"generated-kdrive-home-fixture"}"#.utf8)
        try keychain.writeVersioned(service: service, item: item, replacing: item, bytes: unknown, label: "Traverse kDrive API")
        await #expect(throws: KDriveSavedConnection.Failure.unavailable) { try await vault.load(matching: valid) }
        // The exact stale credential remains removable without loading its payload.
        let reads = keychain.credentialReadCount
        try await vault.forget(matching: valid)
        #expect(keychain.credentialReadCount == reads)
    }

    @Test func profileAcceptsOnlyAPlainDisplayLabel() throws {
        let bytes = Data(#"{"id":17,"display_name":"  Équipe 林  ","email":"generated@example.test"}"#.utf8)
        let profile = try JSONDecoder().decode(KDriveRESTProfile.self, from: bytes)
        #expect(profile.id == 17 && profile.accountLabel == "Équipe 林")
    }

    @Test(arguments: [
        #"{"id":17}"#, #"{"id":17,"display_name":null}"#, #"{"id":17,"display_name":12}"#,
        #"{"id":17,"display_name":"   "}"#, #"{"id":17,"display_name":"Next\nLine"}"#,
        #"{"id":17,"display_name":"Hidden \u202E control"}"#
    ])
    func badOptionalProfileLabelLeavesIdentityUsable(_ example: String) throws {
        let profile = try JSONDecoder().decode(KDriveRESTProfile.self, from: Data(example.utf8))
        #expect(profile.id == 17 && profile.accountLabel == nil)
    }

    private static let grant = KDriveSavedGrant(account: .init(userID: 17, organizationID: 27, driveID: 88),
                                               token: "generated-kdrive-home-fixture")
}
