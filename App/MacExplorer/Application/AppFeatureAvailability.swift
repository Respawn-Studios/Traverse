import ExplorerCore
@_spi(ApplicationOwnership) import CloudStorage
import Foundation
@_spi(ApplicationOwnership) import LocalStorage

/// Source-complete ordinary image Format remains held until its separate
/// native acceptance. This app-local switch grants no generated QA authority.
enum NativeAPFSFormatFeature { static let ordinaryEnabled = false }

enum PreviewCloudConnections {
    static var profile: (id: UUID, storage: DevelopmentReviewProfile.Storage)? {
        guard AppFeatureAvailability.hasReleasePreviewProfile, !GeneratedArchiveDriveReview.requested,
              !GeneratedDriveImageReview.requested, !GeneratedSandboxReview.admitted,
              let info = Bundle.main.infoDictionary, let caseID = info["MacExplorerReviewCase"] as? String,
              let id = UUID(uuidString: caseID) else { return nil }
        let raw = info["MacExplorerReviewStorage"] as? String ?? DevelopmentReviewProfile.Storage.repository.rawValue
        guard let storage = DevelopmentReviewProfile.Storage(rawValue: raw) else { return nil }
        return (id, storage)
    }

    static var available: Bool { profile != nil }

    static func hasNativeCallbacks(in bundle: Bundle) -> Bool {
        hasNativeCallbacks(in: bundle.infoDictionary ?? [:])
    }

    static func hasNativeCallbacks(in info: [String: Any]) -> Bool {
        var expected: [(name: String, scheme: String)] = []
        if let rawGoogleClient = info["TraverseGoogleDrivePreviewClientID"] {
            guard let client = rawGoogleClient as? String,
                  let scheme = GoogleDriveAccountConsent.installedCallbackScheme(for: client) else { return false }
            expected.append((DevelopmentReviewProfile.identifier + ".google-drive", scheme))
        }
        if let rawMicrosoftClient = info["TraverseOneDrivePreviewClientID"] {
            guard let client = rawMicrosoftClient as? String, OneDriveConsent.validClientID(client) else { return false }
            expected.append((DevelopmentReviewProfile.identifier + ".onedrive", OneDriveConsent.Registration.preview.callbackScheme))
        }
        if let rawDropboxKey = info["TraverseDropboxPreviewAppKey"] {
            guard let key = rawDropboxKey as? String, DropboxConsent.validAppKey(key) else { return false }
            expected.append((DevelopmentReviewProfile.identifier + ".dropbox", "db-" + key.lowercased()))
        }
        if let rawPCloudKey = info["TraversePCloudPreviewClientKey"] {
            guard let key = rawPCloudKey as? String,
                  let scheme = PCloudRESTConsent.callbackScheme(for: key) else { return false }
            expected.append((DevelopmentReviewProfile.identifier + ".pcloud", scheme))
        }
        guard !expected.isEmpty, let actual = info["CFBundleURLTypes"] as? [[String: Any]], actual.count == expected.count
        else { return false }
        return zip(actual, expected).allSatisfy { type, callback in
            Set(type.keys) == ["CFBundleURLName", "CFBundleURLSchemes"]
                && type["CFBundleURLName"] as? String == callback.name
                && type["CFBundleURLSchemes"] as? [String] == [callback.scheme]
        }
    }
}

enum DirectCloudConnections {
    static let shippingBundleIdentifier = "com.respawnstudios.traverse"

    static var available: Bool {
        AppFeatureAvailability.policy.edition == .directPublic
            && !GeneratedArchiveDriveReview.requested
            && !GeneratedDriveImageReview.requested
    }

    static func hasNativeCallbacks(in bundle: Bundle) -> Bool {
        hasNativeCallbacks(in: bundle.infoDictionary ?? [:])
    }

    static func hasNativeCallbacks(in info: [String: Any]) -> Bool {
        var expected: [(name: String, scheme: String)] = []
        if let rawGoogleClient = info["TraverseGoogleDriveClientID"] {
            guard let client = rawGoogleClient as? String,
                  let scheme = GoogleDriveAccountConsent.installedCallbackScheme(for: client) else { return false }
            expected.append((shippingBundleIdentifier + ".google-drive", scheme))
        }
        if let rawMicrosoftClient = info["TraverseOneDriveClientID"] {
            guard let client = rawMicrosoftClient as? String, OneDriveConsent.validClientID(client) else { return false }
            expected.append((shippingBundleIdentifier + ".onedrive", OneDriveConsent.Registration.directPublic.callbackScheme))
        }
        if let rawDropboxKey = info["TraverseDropboxAppKey"] {
            guard let key = rawDropboxKey as? String, DropboxConsent.validAppKey(key) else { return false }
            expected.append((shippingBundleIdentifier + ".dropbox", "db-" + key.lowercased()))
        }
        if let rawPCloudKey = info["TraversePCloudClientKey"] {
            guard let key = rawPCloudKey as? String,
                  let scheme = PCloudRESTConsent.callbackScheme(for: key) else { return false }
            expected.append((shippingBundleIdentifier + ".pcloud", scheme))
        }
        guard !expected.isEmpty, let actual = info["CFBundleURLTypes"] as? [[String: Any]], actual.count == expected.count
        else { return false }
        return zip(actual, expected).allSatisfy { type, callback in
            Set(type.keys) == ["CFBundleURLName", "CFBundleURLSchemes"]
                && type["CFBundleURLName"] as? String == callback.name
                && type["CFBundleURLSchemes"] as? [String] == [callback.scheme]
        }
    }

    static func isRegisteredOAuthCallbackURL(_ url: URL) -> Bool {
        guard !url.isFileURL, let scheme = url.scheme?.lowercased(), !scheme.isEmpty else { return false }
        guard let urlTypes = Bundle.main.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]] else { return false }
        return urlTypes.contains { entry in
            guard let name = entry["CFBundleURLName"] as? String,
                  name.hasSuffix(".google-drive") || name.hasSuffix(".onedrive") || name.hasSuffix(".dropbox") || name.hasSuffix(".pcloud"),
                  let schemes = entry["CFBundleURLSchemes"] as? [String] else { return false }
            return schemes.contains { $0.lowercased() == scheme }
        }
    }
}

/// The common presentation policy for both product packages. This is not an
/// entitlement check: operation owners and signed helpers retain that authority.
enum AppFeatureAvailability {
    static let policy = ProductCapabilities(edition: edition)

    static var hasReleasePreviewProfile: Bool {
        #if DEBUG || TRAVERSE_SFTP_EDITOR_QA || MAC_EXPLORER_DISTRIBUTION
        false
        #else
        policy.edition == .preview && AppStorageLocations.layout != nil
        #endif
    }

    static func allows(_ feature: ProductCapabilities.Feature) -> Bool {
        if GeneratedDriveImageReview.requested {
            return GeneratedDriveImageReview.warmAdmitted && feature == .apfsVolumeCreation
        }
        if GeneratedArchiveDriveReview.requested {
            guard GeneratedArchiveDriveReview.archiveAdmitted else { return false }
            switch feature {
            case .archiveTabs, .tarBrowsing:
                return true
            case .archiveTextPreview:
                return !GeneratedArchiveDriveReview.tarPromisesAdmitted
            case .archiveExternalPromises:
                return GeneratedArchiveDriveReview.tarPromisesForwardAdmitted
            case .archiveTARTreeExtraction, .archiveTARSingleFileExtraction:
                return GeneratedArchiveDriveReview.tarPromisesAdmitted
            case .tarCreation, .authoredZIPChanges, .archiveMemberChanges:
                return GeneratedArchiveDriveReview.archiveForwardAdmitted
            default:
                return false
            }
        }
        // This generated certificate role authenticates and lists metadata
        // only. It cannot select a product mutation/body-transfer candidate.
        if GeneratedSandboxReview.certificateConnectionAdmitted { return false }
        // This exact QA visit selects only its TAR Create capability.
        if GeneratedSandboxReview.nativeTARCreateAdmitted { return feature == .tarCreation }
        // Other signed visits cannot inherit ordinary Preview/beta TAR
        // availability through their shared private-beta presentation role.
        if GeneratedSandboxReview.admitted && feature == .tarCreation { return false }
        if GeneratedSandboxReview.archivePromiseAdmitted {
            return feature == .archiveTabs || feature == .archiveExternalPromises
        }
        if GeneratedSandboxReview.archiveInternalAdmitted {
            return feature == .archiveTabs || feature == .tarBrowsing || feature == .archiveInternalTransfers
        }
        // The counted local archive review needs browsing plus its separately
        // admitted extraction owners, never another product feature's writes.
        if GeneratedSandboxReview.archivePublicAccessAdmitted {
            switch feature {
            case .archiveTabs, .tarBrowsing, .archiveTextPreview: break
            default: return false
            }
        }
        if GeneratedSandboxReview.publicSelectionDownloadAdmitted {
            // Real session/body and group/folder gates stay protocol-specific.
            guard feature == .serverSingleFileDownloads else { return false }
        }
        return policy.allows(feature)
    }

    static var editionTitle: String {
        switch policy.edition {
        case .development: "Development"
        case .preview: "Local Preview"
        case .privateBeta: "Private Beta"
        case .publicRelease: "Open Source"
        case .directPublic: "Direct Edition"
        case .appStore: "App Store"
        case .unrecognized: "Review Build"
        }
    }

    private static var edition: ProductCapabilities.Edition {
        // The already-admitted generated sandbox uses the shipping presentation
        // policy. Its separate operation gates still control every QA mutation.
        #if TRAVERSE_SFTP_EDITOR_QA
        if GeneratedSandboxReview.admitted { return .privateBeta }
        #endif
        let bundle = Bundle.main
        let channel = bundle.object(forInfoDictionaryKey: "MacExplorerDistributionChannel") as? String
        if bundle.bundleIdentifier == "local.macexplorer.preview", channel == "development-preview" {
            return .preview
        }
        if bundle.bundleIdentifier == "local.macexplorer.development", channel == nil || channel == "development" {
            return .development
        }
        #if MAC_EXPLORER_DISTRIBUTION
        if bundle.bundleIdentifier == "com.respawnstudios.traverse" {
            if channel == "app-store" { return .appStore }
            #if TRAVERSE_PRIVATE_UPDATER
            if channel == "developer-id",
               bundle.object(forInfoDictionaryKey: "MacExplorerAccessPolicy") as? String == "sandbox-selected-v1" {
                return .privateBeta
            }
            #endif
            #if TRAVERSE_PUBLIC_UPDATER
            if channel == "developer-id",
               bundle.object(forInfoDictionaryKey: "MacExplorerAccessPolicy") as? String == "sandbox-selected-v1",
               bundle.object(forInfoDictionaryKey: "TraversePublicUpdaterVersion") as? String == "2.10.0",
               bundle.object(forInfoDictionaryKey: "TraversePrivateUpdaterVersion") == nil {
                return .publicRelease
            }
            #endif
            #if TRAVERSE_PUBLIC_UPDATER && TRAVERSE_LOCAL_USER_DIRECT
            if DirectPublicEditionIdentity.matches(identifier: bundle.bundleIdentifier,
                                                  info: bundle.infoDictionary ?? [:]) {
                return .directPublic
            }
            #endif
        }
        #endif
        return .unrecognized
    }
}
