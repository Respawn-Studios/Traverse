import Foundation

@_spi(ApplicationOwnership)
public enum DropboxFailure: Error, Equatable, Sendable {
    case invalidConfiguration, invalidCallback, approvalDenied, approvalUnavailable, incompleteGrant
    case changed, disconnected, busy, unavailable, accessDenied, unexpectedReply, responseLimit
    case unsupportedFile, unsupportedText, draftTooLarge, folderDownloadUnavailable, folderPaneCopyUnavailable
    case deletedVersionUnavailable
    case downloadStagingUnavailable, uploadStagingUnavailable
    case newItemsUnavailable, nameInUse, publicationNeedsReview, activityUnavailable
    case localUploadUnavailable, localUploadChanged, invalidUploadGroup, invalidUploadFolder, renameUnavailable, renameRequiresEmptyFolder, caseOnlyRename, trashUnavailable
    case localChecksumUnavailable, localChecksumChanged
    case savedConnectionMissing, savedConnectionUnavailable, savedConnectionExists, savedAccountChanged, reconnectAccountChanged
    case personalAccessUnavailable

    public var userMessage: String {
        switch self {
        case .invalidConfiguration: "The Dropbox connection hasn’t been configured for this build."
        case .invalidCallback: "Dropbox returned a sign-in that Traverse couldn’t verify."
        case .approvalDenied: "Dropbox sign-in was cancelled."
        case .approvalUnavailable: "The browser couldn’t start Dropbox sign-in."
        case .incompleteGrant: "Dropbox didn’t confirm the access requested by Traverse."
        case .changed: "The Dropbox folder or selection changed. Refresh and try again."
        case .disconnected: "Connect to Dropbox again to continue."
        case .busy: "Wait for the current Dropbox request to finish."
        case .unavailable: "Traverse couldn’t reach Dropbox. Try again when the connection returns."
        case .accessDenied: "Dropbox denied access to this location."
        case .unexpectedReply: "Traverse couldn’t read this Dropbox response."
        case .responseLimit: "This Dropbox response is too large to show completely."
        case .unsupportedFile: "Dropbox didn’t supply an available revision and checksum for this file, or it is over the download limit."
        case .unsupportedText: "This file isn’t supported UTF-8 text. Download a checked copy to open it elsewhere."
        case .draftTooLarge: "Dropbox text drafts can contain up to 256 KiB. Your local draft is still available."
        case .folderDownloadUnavailable: "Choose an unshared Dropbox folder with up to 16 files, 8 subfolders, and 16 MiB of available data."
        case .folderPaneCopyUnavailable: "Choose an unshared Dropbox folder with up to eight files, each 4 MiB or less, and no subfolders."
        case .deletedVersionUnavailable: "Dropbox didn’t provide a checked earlier file version for this entry."
        case .downloadStagingUnavailable: "Traverse couldn’t prepare private storage for this Dropbox download."
        case .uploadStagingUnavailable: "Traverse couldn’t prepare private storage for this Dropbox upload."
        case .newItemsUnavailable: "Allow changes when connecting to Dropbox, then return to the App Folder."
        case .nameInUse: "Dropbox already has an item with this name. Choose another name."
        case .publicationNeedsReview: "Check the unconfirmed request in Dropbox Activity before using this name again."
        case .activityUnavailable: "Traverse couldn’t access the local Dropbox activity record."
        case .invalidUploadGroup: "Choose up to eight local files with distinct names that this provider accepts."
        case .invalidUploadFolder: "Choose an empty local folder or one containing up to eight files of at most 4 MiB each."
        case .localUploadUnavailable: "Choose available local files outside cloud storage."
        case .localUploadChanged: "The selected local file changed. Choose it again before uploading."
        case .localChecksumUnavailable: "Choose a downloaded file of up to 16 MiB on this Mac, outside cloud storage."
        case .localChecksumChanged: "The local file changed during comparison. Choose it again."
        case .trashUnavailable: "Choose one checked, unshared file in the Dropbox App Folder."
        case .renameUnavailable: "Choose an unshared empty folder or an available, unshared and unlocked file in the Dropbox App Folder."
        case .renameRequiresEmptyFolder: "Traverse couldn’t confirm that this Dropbox folder is empty."
        case .caseOnlyRename: "Dropbox requires a name that differs by more than capitalization."
        case .savedConnectionMissing: "There’s no saved Dropbox sign-in on this Mac."
        case .savedConnectionUnavailable: "Traverse couldn’t access the saved Dropbox sign-in in Keychain."
        case .savedConnectionExists: "Dropbox already has a saved sign-in. It was kept."
        case .savedAccountChanged: "Dropbox returned a different account from the saved sign-in."
        case .reconnectAccountChanged: "Sign in to the Dropbox account that originally opened this tab."
        case .personalAccessUnavailable: "Connect with a Full Dropbox app key and approve access to a personal Dropbox account."
        }
    }

    static func apiStatus(_ code: Int) -> Self {
        switch code {
        case 401: .disconnected
        case 403: .accessDenied
        case 409: .changed
        case 429: .busy
        case 500...599: .unavailable
        default: .unexpectedReply
        }
    }
}

@_spi(ApplicationOwnership)
public enum DropboxAccess: Hashable, Sendable {
    case appFolder, personalDropbox
}

@_spi(ApplicationOwnership)
public enum DropboxPersonalFileAccess: String, Codable, Sendable {
    case disabled, topLevel, personalFolders

    var allowsNewFiles: Bool { self != .disabled }

    func allowsNewFiles(inRoot isRoot: Bool) -> Bool {
        self == .personalFolders || self == .topLevel && isRoot
    }
}

/// One pending native-app sign-in. Only its short-lived code may be sent to
/// Dropbox's token endpoint, carrying this attempt's independent verifier.
@_spi(ApplicationOwnership)
public struct DropboxConsent: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    private static let readScopes = ["account_info.read", "files.metadata.read", "files.content.read"]
    let appKey: String
    let access: DropboxAccess
    let allowsNewItems: Bool
    let allowsPersonalFolderCreation: Bool
    let personalFileAccess: DropboxPersonalFileAccess
    let allowsPersonalTextUpdates: Bool
    let remembersSignIn: Bool
    var requestedScopes: [String] {
        Self.scopes(allowingNewItems: allowsNewItems || allowsPersonalFolderCreation || personalFileAccess.allowsNewFiles
            || allowsPersonalTextUpdates)
    }

    static func scopes(allowingNewItems: Bool) -> [String] {
        allowingNewItems ? readScopes + ["files.content.write"] : readScopes
    }
    private let state: String
    private let verifier: String
    private let confirmsAccount: Bool
    let redirectURL: URL
    public var callbackScheme: String { redirectURL.scheme! }
    public var description: String { "<Dropbox consent>" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }

    public static func validAppKey(_ key: String) -> Bool {
        (8...128).contains(key.utf8.count) && key.utf8.allSatisfy {
            (48...57).contains($0) || (97...122).contains($0)
        }
    }

    public init(appKey: String, allowingNewItems: Bool = false, rememberingSignIn: Bool = false,
                access: DropboxAccess = .appFolder, allowingPersonalFolderCreation: Bool = false,
                personalFileAccess: DropboxPersonalFileAccess = .disabled, allowingPersonalTextUpdates: Bool = false,
                confirmingAccount: Bool = false) throws {
        guard let state = NativeOAuthPKCE.randomValue(), let verifier = NativeOAuthPKCE.randomValue() else {
            throw DropboxFailure.approvalUnavailable
        }
        try self.init(appKey: appKey, state: state, verifier: verifier,
            allowingNewItems: allowingNewItems, rememberingSignIn: rememberingSignIn, access: access,
            allowingPersonalFolderCreation: allowingPersonalFolderCreation, personalFileAccess: personalFileAccess,
            allowingPersonalTextUpdates: allowingPersonalTextUpdates, confirmingAccount: confirmingAccount)
    }

    init(appKey: String, state: String, verifier: String, allowingNewItems: Bool = false,
         rememberingSignIn: Bool = false, access: DropboxAccess = .appFolder,
         allowingPersonalFolderCreation: Bool = false, personalFileAccess: DropboxPersonalFileAccess = .disabled,
         allowingPersonalTextUpdates: Bool = false, confirmingAccount: Bool = false) throws {
        guard Self.validAppKey(appKey), (8...128).contains(state.utf8.count), state.utf8.allSatisfy(NativeOAuthPKCE.isUnreserved),
              (43...128).contains(verifier.utf8.count), verifier.utf8.allSatisfy(NativeOAuthPKCE.isUnreserved),
              access == .appFolder || !allowingNewItems,
              access == .personalDropbox || (!allowingPersonalFolderCreation && !personalFileAccess.allowsNewFiles && !allowingPersonalTextUpdates),
              let redirectURL = URL(string: "db-\(appKey)://2/token") else { throw DropboxFailure.invalidConfiguration }
        self.appKey = appKey
        self.access = access
        allowsNewItems = allowingNewItems
        allowsPersonalFolderCreation = allowingPersonalFolderCreation
        self.personalFileAccess = personalFileAccess
        allowsPersonalTextUpdates = allowingPersonalTextUpdates
        remembersSignIn = rememberingSignIn
        self.state = state
        self.verifier = verifier
        confirmsAccount = confirmingAccount
        self.redirectURL = redirectURL
    }

    public var authorizationURL: URL {
        var parts = URLComponents()
        parts.scheme = "https"
        parts.host = "www.dropbox.com"
        parts.path = "/oauth2/authorize"
        parts.queryItems = [
            .init(name: "client_id", value: appKey),
            .init(name: "redirect_uri", value: redirectURL.absoluteString),
            .init(name: "response_type", value: "code"),
            .init(name: "token_access_type", value: remembersSignIn ? "offline" : "online"),
            .init(name: "scope", value: requestedScopes.joined(separator: " ")),
            .init(name: "state", value: state),
            .init(name: "code_challenge", value: NativeOAuthPKCE.challenge(for: verifier)),
            .init(name: "code_challenge_method", value: "S256"),
        ]
        if confirmsAccount { parts.queryItems?.append(.init(name: "force_reapprove", value: "true")) }
        return parts.url!
    }

    func tokenRequest(for callback: URL) throws -> URLRequest {
        let code: String
        do {
            code = try NativeOAuthPKCE.checkedCode(callback, returningTo: redirectURL, state: state,
                                                  maximumFields: 8, maximumCodeBytes: 2_048)
        } catch NativeOAuthPKCE.CallbackFailure.denied { throw DropboxFailure.approvalDenied }
        catch NativeOAuthPKCE.CallbackFailure.refused { throw DropboxFailure.incompleteGrant }
        catch { throw DropboxFailure.invalidCallback }
        var request = URLRequest(url: DropboxEndpoint.token.url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = NativeOAuthPKCE.formBody([
            .init(name: "grant_type", value: "authorization_code"),
            .init(name: "client_id", value: appKey),
            .init(name: "redirect_uri", value: redirectURL.absoluteString),
            .init(name: "code", value: code),
            .init(name: "code_verifier", value: verifier),
        ])
        return request
    }

    #if DEBUG
    @_spi(Qualification)
    public static func generated(allowingNewItems: Bool = false, rememberingSignIn: Bool = false, access: DropboxAccess = .appFolder,
                                 allowingPersonalFolderCreation: Bool = false, personalFileAccess: DropboxPersonalFileAccess = .disabled,
                                 allowingPersonalTextUpdates: Bool = false) throws
        -> (consent: Self, callback: URL) {
        let consent = try Self(appKey: "generatedappkey", state: "generated-state",
            verifier: String(repeating: "v", count: 43), allowingNewItems: allowingNewItems, rememberingSignIn: rememberingSignIn,
            access: access, allowingPersonalFolderCreation: allowingPersonalFolderCreation,
            personalFileAccess: personalFileAccess, allowingPersonalTextUpdates: allowingPersonalTextUpdates)
        var parts = URLComponents(url: consent.redirectURL, resolvingAgainstBaseURL: false)!
        parts.queryItems = [.init(name: "state", value: "generated-state"), .init(name: "code", value: "generated-code")]
        return (consent, parts.url!)
    }
    #endif
}

enum DropboxEndpoint: String {
    case token = "/oauth2/token"
    case account = "/2/users/get_current_account"
    case spaceUsage = "/2/users/get_space_usage"
    case list = "/2/files/list_folder"
    case continueList = "/2/files/list_folder/continue"
    case searchNames = "/2/files/search_v2"
    case continueSearch = "/2/files/search/continue_v2"
    case metadata = "/2/files/get_metadata"
    case listRevisions = "/2/files/list_revisions"
    case download = "/2/files/download"
    case newFolder = "/2/files/create_folder_v2"
    case rename = "/2/files/move_v2"
    case trash = "/2/files/delete_v2"
    case upload = "/2/files/upload"

    var url: URL {
        URL(string: (self == .download || self == .upload ? "https://content.dropboxapi.com" : "https://api.dropboxapi.com") + rawValue)!
    }

    var readableStatuses: Set<Int> {
        switch self {
        case .metadata, .newFolder, .upload, .rename, .trash: [200, 409]
        default: [200]
        }
    }

    var usesPathRoot: Bool {
        switch self { case .token, .account, .spaceUsage: false; default: true }
    }
}

struct DropboxHTTP: Sendable {
    struct Reply: Sendable {
        let status: Int
        var body = Data()
        var fileMetadata: String?
        var encoding: String?
        var contentRange: String?
        var contentLength: String?
    }

    typealias Send = @Sendable (URLRequest, Int) async throws -> Reply
    typealias Receive = @Sendable (URLRequest, Int, @Sendable (Reply) throws -> Void,
                                   @Sendable (Data, Int) async throws -> Void) async throws -> Void
    typealias Upload = @Sendable (URLRequest, ProviderStagedUploadInput, Int) async throws -> Reply
    let send: Send
    let receive: Receive
    let upload: Upload

    init(receiving: Receive? = nil, uploading: Upload? = nil, send: @escaping Send) {
        self.send = send
        upload = uploading ?? { request, _, limit in try await send(request, limit) }
        receive = receiving ?? { request, length, verify, consume in
            let reply = try await send(request, length)
            try verify(reply)
            guard reply.body.count == length else { throw DropboxFailure.unexpectedReply }
            for offset in stride(from: 0, to: length, by: ProviderTransferSpool.chunkBytes) {
                try Task.checkCancellation()
                let start = reply.body.startIndex + offset
                let end = min(start + ProviderTransferSpool.chunkBytes, reply.body.endIndex)
                try await consume(reply.body[start..<end], offset)
            }
        }
    }

    static func native() -> Self {
        let transport = BoundedProviderHTTPS()
        let uploads = BoundedProviderHTTPS(resourceTimeout: 180)
        let streaming = BoundedProviderHTTPS(resourceTimeout: 300)
        let headers = ["Dropbox-API-Result", "Content-Encoding", "Content-Range", "Content-Length"]
        let receive: Receive = { request, length, verify, consume in
            guard request.httpMethod == "POST", request.url == DropboxEndpoint.download.url
            else { throw DropboxFailure.invalidConfiguration }
            do {
                try await streaming.receive(request, exactly: length, chunkBytes: ProviderTransferSpool.chunkBytes, headers: headers,
                    verify: { try verify(makeReply($0)) }, consume: consume)
            } catch let failure as BoundedProviderHTTPS.Failure { throw map(failure) }
        }
        let upload: Upload = { request, input, limit in
            guard request.httpMethod == "POST", request.url == DropboxEndpoint.upload.url,
                  request.httpBody == nil, request.httpBodyStream != nil,
                  request.value(forHTTPHeaderField: "Content-Type") == "application/octet-stream",
                  request.value(forHTTPHeaderField: "Content-Length") == String(input.length),
                  DropboxUploadSelection.stagedSizes.contains(input.length) else { throw DropboxFailure.invalidConfiguration }
            do {
                return makeReply(try await uploads.send(request, reading: DropboxEndpoint.upload.readableStatuses,
                    limit: limit, headers: headers, delegate: input))
            } catch let failure as BoundedProviderHTTPS.Failure { throw map(failure) }
        }
        return .init(receiving: receive, uploading: upload) { request, limit in
            guard request.httpMethod == "POST", let url = request.url,
                  let endpoint = DropboxEndpoint(rawValue: url.path), endpoint.url == url else { throw DropboxFailure.invalidConfiguration }
            do {
                let reply = try await transport.send(request, reading: endpoint.readableStatuses, limit: limit,
                    headers: headers)
                return makeReply(reply)
            } catch let failure as BoundedProviderHTTPS.Failure { throw map(failure) }
        }
    }

    private static func makeReply(_ reply: BoundedProviderHTTPS.Reply) -> Reply {
        .init(status: reply.status, body: reply.body, fileMetadata: reply.headers["Dropbox-API-Result"],
              encoding: reply.headers["Content-Encoding"], contentRange: reply.headers["Content-Range"],
              contentLength: reply.headers["Content-Length"])
    }

    private static func map(_ failure: BoundedProviderHTTPS.Failure) -> DropboxFailure {
        switch failure {
        case .invalidAddress: .invalidConfiguration
        case .unexpectedReply: .unexpectedReply
        case .responseLimit: .responseLimit
        case .unavailable: .unavailable
        }
    }
}
