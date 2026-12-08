import Foundation

/// Confirmation and session-lifecycle behavior for cloud storage connections.
///
/// Additive actions (drag-and-drop upload, paste, local-to-cloud copy) run
/// immediately by default for low-friction workflows, while overwrites,
/// conflicts, and permanent deletions stay safely confirmed. Every flag can be
/// customized globally in Settings or overridden per connection.
public struct CloudConfirmationPolicy: Codable, Equatable, Sendable {
    public var confirmAdditiveUploads: Bool
    public var confirmOverwritesAndConflicts: Bool
    public var confirmPermanentDeletions: Bool
    /// `nil` inherits the global `asksBeforeMovingToTrash` preference.
    public var confirmTrash: Bool?
    public var autoRefreshSessions: Bool

    public init(
        confirmAdditiveUploads: Bool = false,
        confirmOverwritesAndConflicts: Bool = true,
        confirmPermanentDeletions: Bool = true,
        confirmTrash: Bool? = nil,
        autoRefreshSessions: Bool = true
    ) {
        self.confirmAdditiveUploads = confirmAdditiveUploads
        self.confirmOverwritesAndConflicts = confirmOverwritesAndConflicts
        self.confirmPermanentDeletions = confirmPermanentDeletions
        self.confirmTrash = confirmTrash
        self.autoRefreshSessions = autoRefreshSessions
    }

    public static let frictionlessDefault = Self(
        confirmAdditiveUploads: false,
        confirmOverwritesAndConflicts: true,
        confirmPermanentDeletions: true,
        confirmTrash: nil,
        autoRefreshSessions: true
    )

    public static let sensitiveConnection = Self(
        confirmAdditiveUploads: true,
        confirmOverwritesAndConflicts: true,
        confirmPermanentDeletions: true,
        confirmTrash: true,
        autoRefreshSessions: true
    )
}

/// Optional per-connection preference override keyed by a stable connection or
/// saved-shortcut identifier.
public struct CloudConnectionPreferenceOverride: Codable, Equatable, Sendable, Identifiable {
    public let connectionKey: String
    public var displayName: String
    public var usesCustomPolicy: Bool
    public var policy: CloudConfirmationPolicy

    public var id: String { connectionKey }

    public init(
        connectionKey: String,
        displayName: String,
        usesCustomPolicy: Bool = true,
        policy: CloudConfirmationPolicy
    ) {
        self.connectionKey = connectionKey
        self.displayName = displayName
        self.usesCustomPolicy = usesCustomPolicy
        self.policy = policy
    }

    public var isValid: Bool {
        !connectionKey.isEmpty && connectionKey.utf8.count <= 256
            && !displayName.isEmpty && displayName.utf8.count <= 256
    }
}

/// Global cloud interaction defaults combined with optional per-connection overrides.
public struct CloudInteractionPreferences: Codable, Equatable, Sendable {
    public static let maximumOverrides = 128

    public var globalDefaults: CloudConfirmationPolicy
    public var connectionOverrides: [String: CloudConnectionPreferenceOverride]

    public init(
        globalDefaults: CloudConfirmationPolicy = .frictionlessDefault,
        connectionOverrides: [String: CloudConnectionPreferenceOverride] = [:]
    ) {
        self.globalDefaults = globalDefaults
        self.connectionOverrides = connectionOverrides
    }

    public var isValid: Bool {
        connectionOverrides.count <= Self.maximumOverrides
            && connectionOverrides.allSatisfy { key, value in key == value.connectionKey && value.isValid }
    }

    public func effectivePolicy(for connectionKey: String?) -> CloudConfirmationPolicy {
        guard let connectionKey,
              let override = connectionOverrides[connectionKey],
              override.usesCustomPolicy else {
            return globalDefaults
        }
        return override.policy
    }

    public func confirmsAdditiveUploads(for connectionKey: String?) -> Bool {
        effectivePolicy(for: connectionKey).confirmAdditiveUploads
    }

    public func confirmsOverwrites(for connectionKey: String?) -> Bool {
        effectivePolicy(for: connectionKey).confirmOverwritesAndConflicts
    }

    public func confirmsPermanentDeletions(for connectionKey: String?) -> Bool {
        effectivePolicy(for: connectionKey).confirmPermanentDeletions
    }

    public func confirmsTrash(for connectionKey: String?, globalDefault: Bool) -> Bool {
        effectivePolicy(for: connectionKey).confirmTrash ?? globalDefault
    }

    public func automaticallyRefreshesSessions(for connectionKey: String?) -> Bool {
        effectivePolicy(for: connectionKey).autoRefreshSessions
    }

    public mutating func setOverride(_ override: CloudConnectionPreferenceOverride) {
        guard override.isValid else { return }
        if !override.usesCustomPolicy {
            connectionOverrides.removeValue(forKey: override.connectionKey)
            return
        }
        if connectionOverrides[override.connectionKey] == nil && connectionOverrides.count >= Self.maximumOverrides {
            return
        }
        connectionOverrides[override.connectionKey] = override
    }

    public mutating func removeOverride(for connectionKey: String) {
        connectionOverrides.removeValue(forKey: connectionKey)
    }

    public var sortedOverrides: [CloudConnectionPreferenceOverride] {
        connectionOverrides.values.sorted {
            $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
        }
    }
}
