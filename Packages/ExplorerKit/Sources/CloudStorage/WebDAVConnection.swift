import ExplorerCore
import Foundation

@_spi(ApplicationOwnership)
public enum PCloudWebDAVRegion: CaseIterable, Sendable {
    case unitedStates, europe

    public var title: String {
        switch self {
        case .unitedStates: "United States"
        case .europe: "Europe"
        }
    }

    var host: String {
        switch self {
        case .unitedStates: "webdav.pcloud.com"
        case .europe: "ewebdav.pcloud.com"
        }
    }
}

@_spi(ApplicationOwnership)
public enum WebDAVFailure: Error, Equatable, Sendable {
    case invalidAddress, differentServer, unavailable, unexpectedReply, responseLimit
    case browserUnavailable, approvalExpired, signInRequired, accessDenied, changed, busy, requestTooEarly, unsupportedFile, unsupportedText
    case savedConnectionMissing, savedConnectionUnavailable, savedConnectionExists, savedAccountChanged
    case reconnectAccountChanged
    case folderCreationUnavailable, nameInUse, folderNeedsReview, activityUnavailable
    case fileCopyUnavailable, fileCopyNeedsReview, localUploadUnavailable, invalidUploadGroup
    case renameUnavailable, renameNeedsReview
    case originalSaveUnavailable, originalSaveNeedsReview, originalLocked
    case versionHistoryUnavailable, versionLabelUnavailable, versionLabelNeedsReview
    case trashUnavailable, searchUnavailable, tagsUnavailable, sharingUnavailable, commentsUnavailable, itemActivityUnavailable
    case browserLinkUnavailable, folderDownloadUnavailable
    case folderPaneCopyUnavailable
    case folderDownloadSizeLimit(maximumMiB: Int)
    case downloadStagingUnavailable
    case uploadStagingUnavailable
    case personalSpaceUnavailable
    case projectSpacesUnavailable
    case openCloudBrowserUnsupported, openCloudBrowserUnavailable, openCloudApprovalExpired, sessionNotSavable, standardPrincipalUnavailable

    public var userMessage: String {
        switch self {
        case .invalidAddress: "Enter the HTTPS address of your server."
        case .differentServer: "The server returned an address outside this installation. Check the server address and try again."
        case .unavailable: "Traverse couldn’t reach the server. Check your connection and try again."
        case .unexpectedReply: "Traverse couldn’t read this server response."
        case .browserLinkUnavailable: "The server didn’t provide a private link for this item."
        case .responseLimit: "This server response is too large to show completely."
        case .browserUnavailable: "Traverse couldn’t open your browser for Nextcloud approval."
        case .approvalExpired: "The Nextcloud approval timed out. Start a new connection to try again."
        case .signInRequired: "The server refused this sign-in. Connect again."
        case .accessDenied: "The server denied access to this location."
        case .changed: "The connection or selection changed. Try again from the current folder."
        case .busy: "Wait for the current server request to finish."
        case .requestTooEarly: "The server asked to try this request later. Refresh and try again shortly."
        case .unsupportedFile: "The server didn’t provide a verified size and version for this file, or it is over the download limit."
        case .unsupportedText: "This file isn’t supported UTF-8 text. Download a checked copy to open it elsewhere."
        case .savedConnectionMissing: "There’s no saved connection on this Mac. Connect again to save one."
        case .savedConnectionUnavailable: "Traverse couldn’t access the saved connection in Keychain."
        case .savedConnectionExists: "This provider already has a saved connection. Forget it before saving a different one."
        case .savedAccountChanged: "The saved sign-in now opens a different account or Personal space. Connect again to use it."
        case .reconnectAccountChanged: "This tab belongs to another server, account, or Personal space. Sign in to the original account to reopen it."
        case .folderCreationUnavailable: "The server hasn’t confirmed permission to create folders here."
        case .nameInUse: "An item already uses that name. Choose another name."
        case .folderNeedsReview: "There’s already an unconfirmed folder request for this name. Check Folder Activity first."
        case .activityUnavailable: "Traverse couldn’t access the local server activity records."
        case .fileCopyUnavailable: "Choose a writable folder in your Nextcloud files."
        case .fileCopyNeedsReview: "Check Copy Activity before using this name again."
        case .localUploadUnavailable: "Choose an available local item within the size limit and outside cloud storage."
        case .invalidUploadGroup: "Choose up to eight available local files up to 4 MiB each, with distinct names."
        case .renameUnavailable: "Nextcloud hasn’t confirmed permission to rename this file here."
        case .renameNeedsReview: "Check Rename Activity before renaming this file or using either name again."
        case .originalSaveUnavailable: "The server did not grant the permissions or lock needed to save this original. Your local draft is still here."
        case .originalSaveNeedsReview: "Check Original Save Activity before updating this file again. Your local draft is still here."
        case .originalLocked: "The server reports an active lock on the original. Compare with the original again once the lock clears."
        case .versionHistoryUnavailable: "This server didn’t make version history available for this file."
        case .versionLabelUnavailable: "Nextcloud hasn’t confirmed an earlier version that can be labelled here."
        case .versionLabelNeedsReview: "Check Version Label Activity before trying to label this version again."
        case .trashUnavailable: "This server didn’t make deleted items available."
        case .searchUnavailable: "This server didn’t make search available here."
        case .tagsUnavailable: "Nextcloud couldn’t show the assigned tags for this account."
        case .sharingUnavailable: "This Nextcloud server didn’t report sharing details for the selected item."
        case .commentsUnavailable: "This Nextcloud server didn’t make comments available for the selected file."
        case .itemActivityUnavailable: "This Nextcloud server didn’t report activity for the selected file."
        case .folderDownloadUnavailable: "Choose a verified folder with up to 16 files, 8 subfolders and four levels."
        case .folderPaneCopyUnavailable: "Choose a Nextcloud folder with up to four direct subfolders and eight files, at most 4 MiB each and 16 MiB total."
        case .folderDownloadSizeLimit(let maximumMiB): "Choose a folder with up to \(maximumMiB) MiB of file data."
        case .downloadStagingUnavailable: "Traverse couldn’t open private download storage. No file was saved."
        case .uploadStagingUnavailable: "Traverse couldn’t open private upload storage."
        case .openCloudBrowserUnsupported: "This server hasn’t enabled secure Traverse browser sign-in. Use an app token or ask your server administrator."
        case .openCloudBrowserUnavailable: "Traverse couldn’t open your browser for OpenCloud sign-in."
        case .openCloudApprovalExpired: "The OpenCloud browser sign-in timed out. Choose Continue in Browser to try again."
        case .sessionNotSavable: "This browser connection is available for this session."
        case .standardPrincipalUnavailable: "This server didn’t report a verifiable WebDAV account."
        case .personalSpaceUnavailable: "The server didn’t provide a Personal space for this account on the chosen installation."
        case .projectSpacesUnavailable: "Project Spaces are unavailable for this connection."
        }
    }

    static func status(_ code: Int) -> Self {
        switch code {
        case 300...399: .differentServer
        case 401: .signInRequired
        case 403: .accessDenied
        case 404, 412: .changed
        case 425: .requestTooEarly
        case 429: .busy
        case 500...599: .unavailable
        default: .unexpectedReply
        }
    }
}

/// The installation's public status, independent of account or file access.
@_spi(ApplicationOwnership)
public struct WebDAVInstallationStatus: Equatable, Sendable {
    public enum State: Equatable, Sendable { case ready, notInstalled, maintenance, requiresUpgrade }
    public let version: String?
    public let state: State
}

/// A transient account observation for replacing one disconnected tab.
@_spi(ApplicationOwnership)
public struct WebDAVReconnectIdentity: Equatable, Sendable, CustomReflectable {
    public let server: WebDAVServer
    let provider: WebDAVProvider
    let account: String
    let personalSpace: Data?
    let isProjectSpace: Bool

    init(server: WebDAVServer, provider: WebDAVProvider, account: String, personalSpace: Data?, isProjectSpace: Bool = false) {
        self.server = server
        self.provider = provider
        self.account = account
        self.personalSpace = personalSpace
        self.isProjectSpace = isProjectSpace
    }

    public var address: String { server.visibleAddress }
    public var classicAccountLabel: String? {
        guard provider.usesClassicFileAPIs, !isProjectSpace, let value = account.removingPercentEncoding,
              (1...96).contains(value.utf16.count), !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { return nil }
        return value
    }
    public var canReopenSameAccount: Bool {
        !isProjectSpace && provider.supportsSavedConnection && (provider != .standard || !account.isEmpty)
    }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

/// Canonical HTTPS origin and installation path, with no user information.
@_spi(ApplicationOwnership)
public struct WebDAVServer: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    private static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
    private let origin: URLComponents
    let path: [String]
    public var isOrigin: Bool { path.isEmpty }
    public var displayName: String { origin.host ?? "WebDAV server" }
    var visibleAddress: String {
        guard var name = origin.host else { return "WebDAV server" }
        if name.contains(":"), !name.hasPrefix("[") { name = "[" + name + "]" }
        if let port = origin.port { name += ":\(port)" }
        if !path.isEmpty { name += "/" + path.joined(separator: "/") }
        return name
    }
    public var description: String { "<WebDAV installation>" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }

    public init(address: String) throws {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 2_048 else { throw WebDAVFailure.invalidAddress }
        let text = trimmed.contains("://") ? trimmed : "https://" + trimmed
        guard var parts = Self.httpsComponents(text), parts.query == nil,
              let path = Self.wirePath(parts.percentEncodedPath) else { throw WebDAVFailure.invalidAddress }
        self.path = path
        parts.scheme = "https"
        parts.host = parts.host?.lowercased()
        if parts.port == 443 { parts.port = nil }
        parts.percentEncodedPath = ""
        origin = parts
    }

    /// Accept copied Nextcloud Files and account-level WebDAV links as a
    /// server address. File names, query values and the username are discarded.
    public static func nextcloudInstallationAddress(fromLink input: String) throws -> String? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parts = httpsComponents(text), let path = wirePath(parts.percentEncodedPath) else { return nil }
        let filesRoute = ["apps", "files"]
        let root: ArraySlice<String>
        if path.suffix(filesRoute.count).elementsEqual(filesRoute) {
            if parts.percentEncodedQuery != nil {
                let keys = (parts.queryItems ?? []).map(\.name)
                guard !keys.isEmpty, keys.count == Set(keys).count,
                      keys.allSatisfy({ ["dir", "fileid", "scrollto", "view"].contains($0) }) else {
                    throw WebDAVFailure.invalidAddress
                }
            }
            let base = path.dropLast(filesRoute.count)
            root = base.last == "index.php" ? base.dropLast() : base
        } else if path.dropLast().suffix(2).elementsEqual(["index.php", "f"]), let item = path.last {
            guard parts.percentEncodedQuery == nil, let number = Int64(item), number > 0, String(number) == item else {
                throw WebDAVFailure.invalidAddress
            }
            root = path.dropLast(3)
        } else {
            let dav = path.indices.dropLast().filter { path[$0] == "remote.php" && path[$0 + 1] == "dav" }
            guard let first = dav.first else { return nil }
            let suffix = path.dropFirst(first + 2)
            guard dav.count == 1, parts.percentEncodedQuery == nil,
                  suffix.isEmpty || (suffix.count == 2 && suffix.first == "files") else {
                throw WebDAVFailure.invalidAddress
            }
            root = path.prefix(first)
        }
        return try normalizedInstallation(parts, root: root)
    }

    /// A copied Spaces WebDAV link identifies an installation only. The account
    /// still discovers its own authorized Personal space after sign-in.
    public static func personalSpaceInstallationAddress(fromLink input: String) throws -> String? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parts = httpsComponents(text), let path = wirePath(parts.percentEncodedPath) else { return nil }
        let routes = path.indices.dropLast().filter { path[$0] == "dav" && path[$0 + 1] == "spaces" }
        guard let index = routes.first else { return nil }
        guard routes.count == 1, parts.percentEncodedQuery == nil, index + 2 < path.count,
              let spaceID = path[index + 2].removingPercentEncoding else { throw WebDAVFailure.invalidAddress }
        let fields = spaceID.split(separator: "$", omittingEmptySubsequences: false)
        guard (1...2).contains(fields.count), let node = fields.last, UUID(uuidString: String(node)) != nil,
              fields.count == 1 || fields[0].utf8.allSatisfy({
                  (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
              }) && !fields[0].isEmpty else { throw WebDAVFailure.invalidAddress }
        let end = index > 0 && path[index - 1] == "remote.php" ? index - 1 : index
        return try normalizedInstallation(parts, root: path.prefix(end))
    }

    private static func normalizedInstallation(_ components: URLComponents, root: ArraySlice<String>) throws -> String {
        var parts = components
        parts.percentEncodedPath = "/" + root.joined(separator: "/")
        parts.percentEncodedQuery = nil
        guard let normalized = parts.url else { throw WebDAVFailure.invalidAddress }
        return try Self(address: normalized.absoluteString).endpoint([]).absoluteString
    }

    public func pydioCellsCollection() throws -> Self {
        if isPydioCellsCollection { return self }
        return try Self(address: endpoint(["dav"], collection: true).absoluteString)
    }

    var isPydioCellsCollection: Bool {
        path.last == "dav" || path.dropLast().last == "dav"
    }

    func originURL() throws -> URL {
        guard let url = origin.url else { throw WebDAVFailure.invalidAddress }
        return url
    }

    func endpoint(_ suffix: [String], collection: Bool = false, query: [URLQueryItem]? = nil) throws -> URL {
        var parts = origin
        let route = (path + suffix).joined(separator: "/")
        parts.percentEncodedPath = "/" + route + (collection && !route.isEmpty ? "/" : "")
        parts.queryItems = query
        guard let url = parts.url else { throw WebDAVFailure.invalidAddress }
        return url
    }

    /// Nextcloud supplies these routes. Only the chosen installation can
    /// receive a poll token. Browser-side login may use its usual SSO.
    func flowURL(_ text: String, permitsQuery: Bool) throws -> URL {
        guard let parts = Self.httpsComponents(text), permitsQuery || parts.query == nil,
              sameOrigin(as: parts), let received = Self.wirePath(parts.percentEncodedPath),
              received.count > path.count, received.starts(with: path), let url = parts.url else {
            throw WebDAVFailure.differentServer
        }
        return url
    }

    func hrefPath(_ text: String) throws -> [String] {
        guard !text.isEmpty, text.utf8.count <= 8_192 else { throw WebDAVFailure.unexpectedReply }
        let parts: URLComponents?
        if text.hasPrefix("/") && !text.hasPrefix("//") {
            parts = URLComponents(string: text, encodingInvalidCharacters: false)
        } else {
            guard let absolute = Self.httpsComponents(text), sameOrigin(as: absolute) else {
                throw WebDAVFailure.differentServer
            }
            parts = absolute
        }
        guard let parts, parts.query == nil, parts.fragment == nil,
              let names = Self.wirePath(parts.percentEncodedPath), names.starts(with: path) else {
            throw WebDAVFailure.unexpectedReply
        }
        return Array(names.dropFirst(path.count))
    }

    /// The principal is an identifier. It may lie outside the selected
    /// collection, and it is never used as a request destination.
    func principalPath(_ href: String) -> String? {
        guard (1...8_192).contains(href.utf8.count), href.utf8.allSatisfy({ (33...126).contains($0) }),
              !href.contains("\\") else { return nil }
        let parts: URLComponents?
        if href.hasPrefix("/") && !href.hasPrefix("//") {
            parts = URLComponents(string: href, encodingInvalidCharacters: false)
        } else {
            guard let absolute = Self.httpsComponents(href), sameOrigin(as: absolute) else { return nil }
            parts = absolute
        }
        guard let parts, parts.query == nil, parts.fragment == nil, let names = Self.wirePath(parts.percentEncodedPath),
              !names.isEmpty else { return nil }
        return parts.percentEncodedPath
    }

    static func wireSegment(_ value: String) -> String? {
        guard !value.isEmpty, value.utf8.count <= 1_024, value != ".", value != "..",
              !value.contains("/"), !value.contains("\\"),
              !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        // Keep paths unambiguous through reverse proxies that decode twice.
        let folded = value.lowercased()
        guard !["%2f", "%5c", "%00", "%25"].contains(where: folded.contains),
              value.removingPercentEncoding != ".", value.removingPercentEncoding != ".." else { return nil }
        return value.addingPercentEncoding(withAllowedCharacters: unreserved)
    }

    static func formToken(_ value: String) -> Data? {
        guard validCredential(value, limit: 8_192),
              let escaped = value.addingPercentEncoding(withAllowedCharacters: unreserved) else { return nil }
        return Data(("token=" + escaped).utf8)
    }

    static func validCredential(_ value: String, limit: Int) -> Bool {
        !value.isEmpty && value.utf8.count <= limit
            && !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    private static func httpsComponents(_ text: String) -> URLComponents? {
        guard text.utf8.count <= 8_192, !text.contains("\\"),
              !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              let parts = URLComponents(string: text, encodingInvalidCharacters: false),
              parts.scheme?.lowercased() == "https", let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.fragment == nil,
              parts.port.map({ (1...65_535).contains($0) }) ?? true, parts.url != nil else { return nil }
        return parts
    }

    private static func wirePath(_ value: String) -> [String]? {
        if value.isEmpty || value == "/" { return [] }
        guard value.hasPrefix("/") else { return nil }
        var names = value.dropFirst()
        if names.hasSuffix("/") { names = names.dropLast() }
        let pieces = names.split(separator: "/", omittingEmptySubsequences: false)
        guard pieces.count <= 128 else { return nil }
        var path: [String] = []
        for piece in pieces {
            guard let decoded = piece.removingPercentEncoding, let wire = wireSegment(decoded) else { return nil }
            path.append(wire)
        }
        return path
    }

    private func sameOrigin(as parts: URLComponents) -> Bool {
        parts.host?.lowercased() == origin.host && (parts.port ?? 443) == (origin.port ?? 443)
    }
}

struct WebDAVHTTPResponse: Sendable {
    let status: Int
    var body = Data()
    var etag: String?
    var encoding: String?
    var contentRange: String?
    var createdFileID: String?
    var lockToken: String?
    var contentLocation: String?

    func requireFullBody(tag: String?) throws {
        guard status == 200 else { throw WebDAVFailure.status(status) }
        guard tag.map({ etag == $0 }) != false, contentRange == nil, encoding.map({ $0.lowercased() == "identity" }) ?? true else {
            throw WebDAVFailure.changed
        }
    }
}

enum WebDAVStagedDownloadKind {
    case selectedFile, folderMember, earlierVersion, trashFile

    var bytes: ClosedRange<Int> {
        switch self {
        case .selectedFile: (WebDAVSession.maximumDownloadBytes + 1)...WebDAVSession.maximumSelectedFileDownloadBytes
        case .folderMember: 1...WebDAVSession.maximumStagedDownloadBytes
        case .earlierVersion: (WebDAVSession.maximumDownloadBytes + 1)...WebDAVSession.maximumStagedDownloadBytes
        case .trashFile: (WebDAVSession.maximumNextcloudTrashCopyBytes + 1)...WebDAVSession.maximumStagedDownloadBytes
        }
    }
}

protocol WebDAVHTTP: Sendable {
    func send(_ request: URLRequest, reading statuses: Set<Int>, limit: Int) async throws -> WebDAVHTTPResponse
    func receiveFile(_ request: URLRequest, length: Int, etag: String?,
                     consume: @Sendable (Data, Int) async throws -> Void) async throws
}

extension WebDAVHTTP {
    // Scripted transports provide bounded whole replies to the same checks.
    func receiveFile(_ request: URLRequest, length: Int, etag: String?,
                     consume: @Sendable (Data, Int) async throws -> Void) async throws {
        let reply = try await send(request, reading: [200], limit: length)
        try reply.requireFullBody(tag: etag)
        guard reply.body.count == length else { throw WebDAVFailure.changed }
        let chunkBytes = ProviderTransferSpool.chunkBytes
        for offset in stride(from: 0, to: length, by: chunkBytes) {
            try Task.checkCancellation()
            try await consume(reply.body.subdata(in: offset..<min(offset + chunkBytes, length)), offset)
        }
    }
}

struct WebDAVHTTPS: WebDAVHTTP {
    private let transport = BoundedProviderHTTPS()
    private let streaming = BoundedProviderHTTPS(resourceTimeout: 300)
    private static let bodyHeaders = ["ETag", "Content-Encoding", "Content-Range"]

    func send(_ request: URLRequest, reading statuses: Set<Int>, limit: Int) async throws -> WebDAVHTTPResponse {
        do {
            let extraHeaders = switch request.httpMethod {
            case "LOCK": ["OC-FileId", "Lock-Token"]
            case "POST": ["OC-FileId", "Content-Location"]
            default: ["OC-FileId"]
            }
            let client = (request.httpMethod == "PUT" || request.httpMethod == "POST") ? streaming : transport
            let reply = try await client.send(request, reading: statuses, limit: limit, headers: Self.bodyHeaders + extraHeaders)
            return Self.project(reply)
        } catch let failure as BoundedProviderHTTPS.Failure { throw Self.map(failure) }
    }

    func receiveFile(_ request: URLRequest, length: Int, etag: String?,
                     consume: @Sendable (Data, Int) async throws -> Void) async throws {
        do {
            try await streaming.receive(request, exactly: length, chunkBytes: min(length, ProviderTransferSpool.chunkBytes),
                headers: Self.bodyHeaders, verify: { try Self.project($0).requireFullBody(tag: etag) }, consume: consume)
        } catch let failure as BoundedProviderHTTPS.Failure { throw Self.map(failure) }
    }

    private static func project(_ reply: BoundedProviderHTTPS.Reply) -> WebDAVHTTPResponse {
        .init(status: reply.status, body: reply.body, etag: reply.headers["ETag"], encoding: reply.headers["Content-Encoding"],
              contentRange: reply.headers["Content-Range"], createdFileID: reply.headers["OC-FileId"], lockToken: reply.headers["Lock-Token"],
              contentLocation: reply.headers["Content-Location"])
    }

    private static func map(_ failure: BoundedProviderHTTPS.Failure) -> WebDAVFailure {
        switch failure {
        case .invalidAddress: .invalidAddress
        case .responseLimit: .responseLimit
        case .unavailable: .unavailable
        case .unexpectedReply: .unexpectedReply
        }
    }
}

struct WebDAVCredential: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    private enum Authentication: Sendable {
        case appCredential(login: String, secret: String)
        case bearer(String, server: WebDAVServer, expires: ContinuousClock.Instant)
    }

    private let authentication: Authentication
    var appCredential: (login: String, secret: String)? {
        guard case .appCredential(let login, let secret) = authentication else { return nil }
        return (login, secret)
    }
    var description: String { "<WebDAV credential>" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }

    init(login: String, secret: String) throws {
        guard WebDAVServer.validCredential(login, limit: 1_024), !login.contains(":"),
              WebDAVServer.validCredential(secret, limit: 8_192) else { throw WebDAVFailure.signInRequired }
        authentication = .appCredential(login: login, secret: secret)
    }

    init(bearer: String, server: WebDAVServer, expires: ContinuousClock.Instant) throws {
        guard (1...8_192).contains(bearer.utf8.count),
              bearer.utf8.allSatisfy({ NativeOAuthPKCE.isUnreserved($0) || [43, 47, 61].contains($0) }),
              expires > .now else { throw WebDAVFailure.signInRequired }
        authentication = .bearer(bearer, server: server, expires: expires)
    }

    func authorize(_ request: inout URLRequest) throws {
        try setAuthorization(&request, verifiedSpaceNameReport: false)
    }

    func authorizeOpenCloudNameReport(_ request: inout URLRequest, at target: URL) throws {
        guard request.httpMethod == "REPORT", request.url == target, target.query == nil,
              request.value(forHTTPHeaderField: "Depth") == "infinity" else { throw WebDAVFailure.accessDenied }
        try setAuthorization(&request, verifiedSpaceNameReport: true)
    }

    private func setAuthorization(_ request: inout URLRequest, verifiedSpaceNameReport: Bool) throws {
        let authorization: String
        switch authentication {
        case .appCredential(let login, let secret):
            let value = Data((login + ":" + secret).utf8).base64EncodedString()
            authorization = "Basic " + value
        case .bearer(let value, let server, let expires):
            guard expires > .now else { throw WebDAVFailure.signInRequired }
            guard let url = request.url,
                  request.httpMethod == "GET" || request.httpMethod == "PROPFIND" || verifiedSpaceNameReport else {
                throw WebDAVFailure.accessDenied
            }
            _ = try server.flowURL(url.absoluteString, permitsQuery: true)
            authorization = "Bearer " + value
        }
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
    }
}

struct NextcloudLogin {
    private struct Approval: Decodable {
        struct Poll: Decodable { let token: String; let endpoint: String }
        let poll: Poll
        let login: String
    }

    private struct Accepted: Decodable {
        let server: String
        let loginName: String
        let appPassword: String
    }

    let http: any WebDAVHTTP
    let approvalTimeout: Duration
    let pollInterval: Duration

    func approve(_ server: WebDAVServer, open: @MainActor @Sendable (URL) -> Bool) async throws -> WebDAVCredential {
        var request = URLRequest(url: try server.endpoint(["index.php", "login", "v2"]))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let response = try await http.send(request, reading: [200], limit: 64 << 10)
        guard response.status == 200 else { throw WebDAVFailure.status(response.status) }
        let approval = try decode(Approval.self, from: response.body)
        let endpoint = try server.flowURL(approval.poll.endpoint, permitsQuery: false)
        let login = try server.flowURL(approval.login, permitsQuery: true)
        guard let form = WebDAVServer.formToken(approval.poll.token) else { throw WebDAVFailure.unexpectedReply }
        try Task.checkCancellation()
        guard await open(login) else { throw WebDAVFailure.browserUnavailable }
        try Task.checkCancellation()
        var poll = URLRequest(url: endpoint)
        poll.httpMethod = "POST"
        poll.httpBody = form
        poll.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        poll.setValue("application/json", forHTTPHeaderField: "Accept")
        let deadline = ContinuousClock.now + approvalTimeout
        while ContinuousClock.now < deadline {
            let reply = try await http.send(poll, reading: [200], limit: 64 << 10)
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw WebDAVFailure.approvalExpired }
            if reply.status == 200 {
                let accepted = try decode(Accepted.self, from: reply.body)
                guard accepted.server.lowercased().hasPrefix("https://"),
                      (try? WebDAVServer(address: accepted.server)) == server else {
                    throw WebDAVFailure.differentServer
                }
                return try WebDAVCredential(login: accepted.loginName, secret: accepted.appPassword)
            }
            guard reply.status == 404 else { throw WebDAVFailure.status(reply.status) }
            try await Task.sleep(for: pollInterval)
        }
        throw WebDAVFailure.approvalExpired
    }

    private func decode<Model: Decodable>(_ type: Model.Type, from data: Data) throws -> Model {
        do { return try JSONDecoder().decode(type, from: data) }
        catch { throw WebDAVFailure.unexpectedReply }
    }
}
