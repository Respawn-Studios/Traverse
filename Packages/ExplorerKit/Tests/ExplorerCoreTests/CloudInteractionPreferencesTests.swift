import ExplorerCore
import Foundation
import Testing

@Suite("CloudInteractionPreferences")
struct CloudInteractionPreferencesTests {
    @Test("Default policy is frictionless for additive uploads and safe for conflicts and permanent deletion")
    func frictionlessDefaultsAndSafeGuards() {
        let prefs = CloudInteractionPreferences()
        #expect(prefs.isValid)
        #expect(!prefs.confirmsAdditiveUploads(for: nil))
        #expect(prefs.confirmsOverwrites(for: nil))
        #expect(prefs.confirmsPermanentDeletions(for: nil))
        #expect(prefs.automaticallyRefreshesSessions(for: nil))
        #expect(!prefs.confirmsTrash(for: nil, globalDefault: false))
        #expect(prefs.confirmsTrash(for: nil, globalDefault: true))
    }

    @Test("Per-connection override isolates sensitive drive without affecting other drives")
    func perConnectionOverrideIsolation() {
        var prefs = CloudInteractionPreferences()
        let workDrive = CloudConnectionPreferenceOverride(
            connectionKey: "gdrive:work-account",
            displayName: "Work Google Drive",
            usesCustomPolicy: true,
            policy: .sensitiveConnection
        )
        prefs.setOverride(workDrive)

        #expect(prefs.confirmsAdditiveUploads(for: "gdrive:work-account"))
        #expect(prefs.confirmsTrash(for: "gdrive:work-account", globalDefault: false))

        // Unrelated drive stays on frictionless global defaults.
        #expect(!prefs.confirmsAdditiveUploads(for: "gdrive:personal-account"))
        #expect(!prefs.confirmsTrash(for: "gdrive:personal-account", globalDefault: false))

        // Switching override back to global removes the custom entry cleanly.
        var reset = workDrive
        reset.usesCustomPolicy = false
        prefs.setOverride(reset)
        #expect(prefs.connectionOverrides.isEmpty)
        #expect(!prefs.confirmsAdditiveUploads(for: "gdrive:work-account"))
    }

    @Test("Codable round-trip preserves global defaults and per-connection overrides")
    func codableRoundTrip() throws {
        var prefs = CloudInteractionPreferences()
        prefs.globalDefaults.confirmAdditiveUploads = true
        prefs.globalDefaults.autoRefreshSessions = false
        prefs.setOverride(.init(
            connectionKey: "onedrive:personal",
            displayName: "OneDrive Personal",
            usesCustomPolicy: true,
            policy: .frictionlessDefault
        ))

        let data = try JSONEncoder().encode(prefs)
        let decoded = try JSONDecoder().decode(CloudInteractionPreferences.self, from: data)
        #expect(decoded == prefs)
        #expect(decoded.confirmsAdditiveUploads(for: nil))
        #expect(!decoded.confirmsAdditiveUploads(for: "onedrive:personal"))
    }
}
