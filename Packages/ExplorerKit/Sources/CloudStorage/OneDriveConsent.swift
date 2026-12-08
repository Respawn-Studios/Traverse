import Foundation

@_spi(ApplicationOwnership)
public enum OneDriveFailure: Error, Equatable, Sendable {
    case invalidConfiguration, invalidCallback, approvalDenied, approvalUnavailable, incompleteGrant
    case personalDriveUnavailable, specialFolderUnavailable, changed, disconnected, busy, unavailable, accessDenied, unexpectedReply, responseLimit
    case unsupportedFile, unsupportedText, unverifiedDownloadAddress, folderDownloadUnavailable, folderPaneCopyUnavailable
    case downloadStagingUnavailable, uploadStagingUnavailable
    case changesUnavailable, nameInUse, activityUnavailable, publicationNeedsReview
    case localUploadUnavailable, localUploadChanged, fileTooLarge, invalidUploadGroup, invalidUploadFolder, invalidConnectedFolder
    case localChecksumUnavailable, localChecksumChanged
    case unverifiedUploadAddress, unverifiedBrowserAddress, invalidDraft, checkedOut
    case savedSignInMissing, savedSignInExists, savedSignInUnavailable, savedAccountChanged
    case reconnectAccountChanged

    public var userMessage: String {
        switch self {
        case .invalidConfiguration: "OneDrive sign-in isn’t configured for this build."
        case .invalidCallback: "Microsoft returned a sign-in that Traverse couldn’t verify."
        case .approvalDenied: "OneDrive sign-in was cancelled."
        case .approvalUnavailable: "The browser couldn’t start Microsoft sign-in."
        case .incompleteGrant: "Microsoft didn’t confirm the requested OneDrive access."
        case .personalDriveUnavailable: "This Microsoft account doesn’t have an active OneDrive or SharePoint drive provisioned (for example, an organizational directory without a Microsoft 365 / SharePoint license)."
        case .specialFolderUnavailable: "This OneDrive folder isn’t available in the connected drive."
        case .changed: "The OneDrive folder or selection changed. Refresh and try again."
        case .disconnected: "Connect to OneDrive again to continue."
        case .busy: "Wait for the current OneDrive request to finish."
        case .unavailable: "Traverse couldn’t reach OneDrive. Try again when the connection returns."
        case .accessDenied: "OneDrive denied access to this location."
        case .unexpectedReply: "Traverse couldn’t read this OneDrive response."
        case .responseLimit: "This OneDrive response is too large to show completely."
        case .unsupportedFile: "OneDrive didn’t supply a checked version and checksum for this file, or it exceeds the download limit."
        case .downloadStagingUnavailable: "Traverse couldn’t prepare private storage for this OneDrive download."
        case .uploadStagingUnavailable: "Traverse couldn’t prepare private storage for this OneDrive upload."
        case .unsupportedText: "This file isn’t supported UTF-8 text. Download a checked copy to open it elsewhere."
        case .unverifiedDownloadAddress: "OneDrive returned a download address Traverse couldn’t verify."
        case .folderDownloadUnavailable: "Choose an unshared OneDrive folder with up to 16 files, 8 subfolders, and 16 MiB of checked data."
        case .folderPaneCopyUnavailable: "Choose an unshared OneDrive folder with up to eight files, each 4 MiB or less, and no subfolders."
        case .changesUnavailable: "OneDrive file changes need a writable connection and an eligible folder. Check access and refresh the folder."
        case .nameInUse: "OneDrive already has an item with this name. Choose another name."
        case .activityUnavailable: "Traverse couldn’t access the local OneDrive Activity record."
        case .publicationNeedsReview: "Check the unconfirmed request in OneDrive Activity before using this name again."
        case .invalidUploadGroup: "Choose up to eight local files with distinct names that this provider accepts."
        case .invalidUploadFolder: "Choose an empty local folder or one with up to eight nonempty files of 4 MiB each. Subfolders aren’t supported."
        case .invalidConnectedFolder: "Choose a folder with up to eight nonempty files, each 4 MiB or less, with names OneDrive accepts. Subfolders aren’t supported."
        case .localUploadUnavailable: "Choose available local files outside cloud storage. You can upload files up to 64 MiB each."
        case .fileTooLarge: "This file exceeds Traverse’s OneDrive upload limit."
        case .localUploadChanged: "The selected local file changed. Choose it again before uploading."
        case .localChecksumUnavailable: "Choose an available file on this Mac, outside cloud storage, up to 16 MiB."
        case .localChecksumChanged: "The local file changed during the check. Choose it again to compare."
        case .unverifiedUploadAddress: "OneDrive returned an upload address Traverse couldn’t verify."
        case .unverifiedBrowserAddress: "OneDrive didn’t return a checked browser address for this item."
        case .invalidDraft: "A OneDrive text copy needs to contain text and be no larger than 64 KiB."
        case .checkedOut: "OneDrive reports that this file is checked out. Check it in before replacing it."
        case .savedSignInMissing: "There’s no saved OneDrive sign-in on this Mac."
        case .savedSignInExists: "Forget the previous saved sign-in before saving a different one."
        case .savedSignInUnavailable: "Traverse couldn’t access or update the saved OneDrive sign-in in Keychain."
        case .savedAccountChanged: "Microsoft returned a different OneDrive account from the saved sign-in."
        case .reconnectAccountChanged: "Choose the Microsoft account that originally opened this OneDrive tab."
        }
    }

    static func apiStatus(_ status: Int) -> Self {
        switch status {
        case 401: .disconnected
        case 403: .accessDenied
        case 404, 409, 410, 412: .changed
        case 423: .checkedOut
        case 429: .busy
        case 500...599: .unavailable
        default: .unexpectedReply
        }
    }
}

/// The consumer authorization code is bound to this attempt, application and native redirect.
@_spi(ApplicationOwnership)
public struct OneDriveConsent: Sendable, CustomDebugStringConvertible, CustomReflectable {
    public static let bundleIdentifier = "local.macexplorer.development"
    public enum Registration: Sendable {
        case development, preview, directPublic

        public var callbackScheme: String {
            switch self {
            case .development: "msauth." + OneDriveConsent.bundleIdentifier
            case .preview: "msauth.local.macexplorer.preview"
            case .directPublic: "msauth.com.respawnstudios.traverse"
            }
        }

        fileprivate var redirect: URL { URL(string: callbackScheme + "://auth")! }
    }
    static let scope = "https://graph.microsoft.com/Files.Read"
    static let changesScope = "https://graph.microsoft.com/Files.ReadWrite"
    static let tokenEndpoint = URL(string: "https://login.microsoftonline.com/common/oauth2/v2.0/token")!
    let clientID: String
    private let registration: Registration
    private let state: String
    private let verifier: String
    let allowsChanges: Bool
    let remembersSignIn: Bool
    var requestedScope: String { Self.requestedScope(allowsChanges: allowsChanges, remembersSignIn: remembersSignIn) }
    public var callbackScheme: String { registration.callbackScheme }
    public var debugDescription: String { "<OneDrive consent>" }
    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }

    public static func validClientID(_ id: String) -> Bool {
        guard id.utf8.count == 36, let address = UUID(uuidString: id) else { return false }
        return address.uuidString.lowercased() == id.lowercased() && id.utf8.contains { $0 != 45 && $0 != 48 }
    }

    public init(clientID: String, registration: Registration = .development,
                allowingChanges: Bool = false, rememberingSignIn: Bool = false) throws {
        guard let state = NativeOAuthPKCE.randomValue(), let verifier = NativeOAuthPKCE.randomValue() else {
            throw OneDriveFailure.approvalUnavailable
        }
        try self.init(clientID: clientID, state: state, verifier: verifier, registration: registration, allowingChanges: allowingChanges,
            rememberingSignIn: rememberingSignIn)
    }

    init(clientID: String, state: String, verifier: String, registration: Registration = .development,
         allowingChanges: Bool = false, rememberingSignIn: Bool = false) throws {
        guard Self.validClientID(clientID), (8...128).contains(state.utf8.count), state.utf8.allSatisfy(NativeOAuthPKCE.isUnreserved),
              (43...128).contains(verifier.utf8.count), verifier.utf8.allSatisfy(NativeOAuthPKCE.isUnreserved) else {
            throw OneDriveFailure.invalidConfiguration
        }
        self.clientID = clientID.lowercased()
        self.registration = registration
        self.state = state
        self.verifier = verifier
        allowsChanges = allowingChanges
        remembersSignIn = rememberingSignIn
    }

    public var authorizationURL: URL {
        var parts = URLComponents()
        parts.scheme = "https"
        parts.host = "login.microsoftonline.com"
        parts.path = "/common/oauth2/v2.0/authorize"
        parts.queryItems = [
            .init(name: "client_id", value: clientID),
            .init(name: "redirect_uri", value: registration.redirect.absoluteString),
            .init(name: "response_type", value: "code"),
            .init(name: "response_mode", value: "query"),
            .init(name: "scope", value: requestedScope),
            .init(name: "state", value: state),
            .init(name: "code_challenge", value: NativeOAuthPKCE.challenge(for: verifier)),
            .init(name: "code_challenge_method", value: "S256"),
            .init(name: "prompt", value: "select_account"),
        ]
        return parts.url!
    }

    func tokenRequest(for callback: URL) throws -> URLRequest {
        let code: String
        do {
            code = try NativeOAuthPKCE.checkedCode(callback, returningTo: registration.redirect, state: state,
                                                  maximumFields: 20, maximumCodeBytes: 8_192)
        } catch NativeOAuthPKCE.CallbackFailure.denied { throw OneDriveFailure.approvalDenied }
        catch NativeOAuthPKCE.CallbackFailure.refused { throw OneDriveFailure.incompleteGrant }
        catch { throw OneDriveFailure.invalidCallback }
        var request = URLRequest(url: Self.tokenEndpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = NativeOAuthPKCE.formBody([
            .init(name: "grant_type", value: "authorization_code"),
            .init(name: "client_id", value: clientID),
            .init(name: "scope", value: requestedScope),
            .init(name: "redirect_uri", value: registration.redirect.absoluteString),
            .init(name: "code", value: code),
            .init(name: "code_verifier", value: verifier),
        ])
        return request
    }

    static func requestedScope(allowsChanges: Bool, remembersSignIn: Bool) -> String {
        let files = allowsChanges ? Self.changesScope : Self.scope
        return remembersSignIn ? files + " offline_access" : files
    }

    static func acceptsScope(_ scope: String, allowsChanges: Bool, remembersSignIn: Bool) -> Bool {
        let scopes = scope.split(whereSeparator: \.isWhitespace).map {
            let lower = $0.lowercased()
            return lower.hasPrefix("https://graph.microsoft.com/") ? String(lower.dropFirst("https://graph.microsoft.com/".count)) : lower
        }
        guard (1...24).contains(scopes.count) else { return false }
        var received = Set(scopes)
        for identityScope in ["user.read", "user.readbasic.all", "openid", "profile", "email"] {
            received.remove(identityScope)
        }
        if remembersSignIn { received.remove("offline_access") }
        let readWriteScopes: Set<String> = ["files.readwrite", "files.readwrite.all"]
        let optionalEnterpriseScopes: Set<String> = [
            "files.read", "files.read.all", "files.readwrite", "files.readwrite.all",
            "files.readwrite.appfolder", "sites.read.all", "sites.readwrite.all"
        ]
        if allowsChanges {
            return !received.isEmpty && received.isSubset(of: optionalEnterpriseScopes) && !received.isDisjoint(with: readWriteScopes)
        }
        return received == ["files.read"] || received == ["files.read", "files.read.all"] || received == ["files.read.all"]
    }

    #if DEBUG
    @_spi(Qualification)
    public static func generated(allowingChanges: Bool = false, rememberingSignIn: Bool = false) throws -> (consent: Self, callback: URL) {
        let consent = try Self(clientID: "722790c5-cebe-4bd4-9dda-bf35a69c01d1", state: "generated-state",
            verifier: String(repeating: "v", count: 43), allowingChanges: allowingChanges, rememberingSignIn: rememberingSignIn)
        var url = URLComponents(url: consent.registration.redirect, resolvingAgainstBaseURL: false)!
        url.queryItems = [.init(name: "state", value: "generated-state"), .init(name: "code", value: "generated-code")]
        return (consent, url.url!)
    }
    #endif
}
