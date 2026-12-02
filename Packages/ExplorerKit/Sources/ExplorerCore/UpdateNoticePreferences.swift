import Foundation

/// Local acknowledgement of the latest build seen in this installation profile.
public struct UpdateNoticePreferences: Codable, Equatable, Sendable {
    public var enabled = true
    public private(set) var lastSeenBuild: UInt64?
    private var legacyNoticePending: Bool?

    public init() {}

    public func shouldPresent(build: UInt64, confirmedInstallation: Bool) -> Bool {
        guard enabled, build > 0 else { return false }
        if let lastSeenBuild { return build > lastSeenBuild }
        return confirmedInstallation || legacyNoticePending == true
    }

    public mutating func record(build: UInt64) {
        guard build > (lastSeenBuild ?? 0) else { return }
        lastSeenBuild = build
        legacyNoticePending = nil
    }

    private enum CodingKeys: String, CodingKey { case enabled, lastSeenBuild, legacyNoticePending }
    private enum LegacyKeys: String, CodingKey { case presentedReleases, launchesBeforeFirstReminder }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try values.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        lastSeenBuild = try values.decodeIfPresent(UInt64.self, forKey: .lastSeenBuild).flatMap { $0 > 0 ? $0 : nil }
        legacyNoticePending = try values.decodeIfPresent(Bool.self, forKey: .legacyNoticePending)
        if lastSeenBuild == nil {
            let legacy = try decoder.container(keyedBy: LegacyKeys.self)
            let releases = try? legacy.decode([String].self, forKey: .presentedReleases)
            lastSeenBuild = (releases ?? []).prefix(64).compactMap { version -> UInt64? in
                guard version.utf8.count <= 68, version.hasSuffix(")"), let start = version.lastIndex(of: "(") else { return nil }
                return UInt64(version[version.index(after: start)..<version.index(before: version.endIndex)])
            }.filter { $0 > 0 }.max()
            // The older Preview saved this preferences shape even though its
            // donation reminder never ran. An empty history still represents
            // a returning installation when both old fields were recorded.
            if lastSeenBuild == nil, releases?.isEmpty == true,
               let launches = try? legacy.decode(Int.self, forKey: .launchesBeforeFirstReminder), (0...2).contains(launches) {
                legacyNoticePending = true
            }
        }
    }
}
