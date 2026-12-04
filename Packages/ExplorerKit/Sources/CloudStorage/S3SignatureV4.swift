import CryptoKit
import ExplorerCore
import Foundation

@_spi(ApplicationOwnership)
public enum S3Failure: Error, Equatable, Sendable {
    case invalidEndpoint, invalidR2Endpoint, invalidBucket, invalidBucketAddress, invalidPrefix, invalidRegion, invalidCredentials
    case differentEndpoint, accessDenied, bucketUnavailable, unavailable, busy, reconnectKeyChanged
    case changed, unexpectedReply, responseLimit, unsupportedObject, unsupportedText, versionHistoryUnavailable, deletedObjectsUnavailable
    case bucketVersioningUnavailable, bucketPublicAccessUnavailable, bucketPublicAccessNotReported
    case bucketEncryptionUnavailable, bucketEncryptionNotReported
    case bucketLifecycleUnavailable, bucketLifecycleNotReported
    case objectTagsRequireVersion, objectLockRequiresVersion, bucketObjectLockUnavailable, bucketObjectLockNotReported
    case downloadStagingUnavailable, uploadStagingUnavailable, folderDownloadUnavailable, archiveDownloadUnavailable, serverCopyUnavailable
    case archiveRestoreUnavailable, archiveRestoreNeedsReview
    case invalidBucketOwner, unsupportedUploadEndpoint, uploadUnavailable, invalidUploadName, nameInUse
    case localUploadUnavailable, localUploadChanged, invalidUploadGroup, invalidUploadFolder, invalidDraft, uploadNeedsReview, activityUnavailable
    case cloudflareUploadSize
    case savedConnectionUnavailable, savedConnectionMissing, savedConnectionExists

    public var userMessage: String {
        switch self {
        case .invalidEndpoint: "Enter the HTTPS address of the S3 server without a bucket or path."
        case .invalidR2Endpoint: "Enter the R2 S3 endpoint shown in your Cloudflare dashboard, without a bucket or path."
        case .invalidBucket: "Enter the exact name of the S3 bucket."
        case .invalidBucketAddress: "Enter an address like s3://bucket/Reports/ with special characters percent-encoded."
        case .invalidPrefix: "Enter a prefix like Reports/2026, or leave it empty to open the bucket."
        case .invalidRegion: "Enter the signing region listed by your storage service."
        case .invalidCredentials: "Enter an access key and secret key, with a session token if the service supplied one."
        case .differentEndpoint: "The server redirected this request. Check the endpoint and signing region."
        case .accessDenied: "The server denied this request. Check the key, region and bucket access."
        case .bucketUnavailable: "The selected bucket is unavailable at this endpoint."
        case .unavailable: "Traverse couldn’t reach the object storage server."
        case .busy: "Wait for the current S3 request to finish."
        case .reconnectKeyChanged: "Use the same access key ID to reconnect. Choose Connect S3 Storage to use a different key."
        case .changed: "The selected object or listing changed. Refresh and try again."
        case .unexpectedReply: "Traverse couldn’t verify this S3 response."
        case .responseLimit: "This S3 response is too large to show completely."
        case .unsupportedObject: "The server didn’t report a checked, readable version of this object within the download limit."
        case .unsupportedText: "This object isn’t supported UTF-8 text. Download a checked copy to open it elsewhere."
        case .versionHistoryUnavailable: "Version History needs a checked current object with a numbered version."
        case .deletedObjectsUnavailable: "Open a folder in Amazon S3 with permission to list object versions."
        case .bucketVersioningUnavailable: "Open the root of an Amazon S3 bucket with permission to read its versioning settings."
        case .bucketPublicAccessUnavailable: "Open the root of an Amazon S3 bucket with permission to read Block Public Access."
        case .bucketPublicAccessNotReported: "Amazon S3 didn’t return Block Public Access settings for this bucket."
        case .bucketEncryptionUnavailable: "Open the root of an Amazon S3 bucket with permission to read default encryption."
        case .bucketEncryptionNotReported: "Amazon S3 didn’t report default encryption for this bucket."
        case .bucketLifecycleUnavailable: "Open the root of an Amazon S3 bucket with permission to read lifecycle rules."
        case .bucketLifecycleNotReported: "Amazon S3 didn’t report lifecycle rules for this bucket."
        case .objectTagsRequireVersion: "Object Tags needs a current numbered version in an Amazon S3 bucket."
        case .objectLockRequiresVersion: "Object Lock Status needs a current numbered version in an Amazon S3 bucket."
        case .bucketObjectLockUnavailable: "Open the root of an Amazon S3 bucket with permission to read its Object Lock settings."
        case .bucketObjectLockNotReported: "Amazon S3 didn’t report Object Lock settings for this bucket."
        case .downloadStagingUnavailable: "Traverse couldn’t open private storage for this Amazon S3 download."
        case .uploadStagingUnavailable: "Traverse couldn’t prepare private storage for this Amazon S3 upload."
        case .folderDownloadUnavailable: "Choose a folder with up to 16 directly readable objects, 8 subfolders, and 16 MiB."
        case .archiveDownloadUnavailable: "Check Archive Availability again. This object needs a currently restored copy within the download limit."
        case .archiveRestoreUnavailable: "This version can’t be restored here. Check Archive Availability again."
        case .archiveRestoreNeedsReview: "Check Archive Activity for the existing request before restoring this version again."
        case .serverCopyUnavailable: "Duplicating this larger object requires an Amazon S3 version ID and a full-object SHA-256 checksum."
        case .invalidBucketOwner: "Enter the bucket owner’s 12-digit AWS account ID."
        case .unsupportedUploadEndpoint: "Uploading needs an AWS regional endpoint and a general-purpose S3 bucket."
        case .uploadUnavailable: "Open the bucket or prefix selected at sign-in and load its full listing before uploading."
        case .invalidUploadName: "Enter a valid name for a new object in this S3 folder."
        case .nameInUse: "An object or folder already uses this name in S3."
        case .localUploadUnavailable: "Choose an available local file with data up to 4 MB outside cloud storage."
        case .localUploadChanged: "The selected local file changed. Choose it again before uploading."
        case .invalidUploadGroup: "Choose up to eight local files with distinct names and 1 byte to 4 MiB each."
        case .invalidUploadFolder: "Choose a local folder with up to eight files of 1 byte to 4 MiB each and no subfolders."
        case .invalidDraft: "A new S3 draft copy needs 1 byte to 64 KiB of UTF-8 text."
        case .uploadNeedsReview: "Review the unconfirmed request in S3 Activity before using this name again."
        case .activityUnavailable: "Traverse couldn’t read or update this Mac’s S3 Activity."
        case .cloudflareUploadSize: "Choose one available local file of 1 byte to 16 MiB for Cloudflare R2."
        case .savedConnectionUnavailable: "Traverse couldn’t access this saved bucket connection in Keychain."
        case .savedConnectionMissing: "This saved bucket shortcut changed. Choose the current shortcut or connect again."
        case .savedConnectionExists: "This provider already has a saved connection. Forget it before saving another one."
        }
    }

    static func status(_ status: Int, listing: Bool = false) -> Self {
        switch status {
        case 301...399: .differentEndpoint
        case 400, 401, 403: .accessDenied
        case 404: listing ? .bucketUnavailable : .changed
        case 412: .changed
        case 429: .busy
        case 500...599: .unavailable
        default: .unexpectedReply
        }
    }
}

@_spi(ApplicationOwnership)
public typealias S3ObjectStorageService = ExplorerCore.S3ObjectStorageService

extension S3ObjectStorageService {
    fileprivate var supportedRegions: [String]? {
        switch self {
        case .digitalOcean: ["ams3", "atl1", "blr1", "fra1", "lon1", "mkc1", "nyc3", "ric1", "sfo2", "sfo3", "sgp1", "syd1", "tor1"]
        case .hetzner: ["fsn1", "nbg1", "hel1"]
        case .scaleway: ["fr-par", "nl-ams", "pl-waw", "it-mil"]
        default: nil
        }
    }
}

@_spi(ApplicationOwnership)
public struct S3BucketTarget: Equatable, Sendable, CustomReflectable {
    private let origin: URLComponents
    public let bucket: String
    let root: [String]
    public let region: String
    public let expectedBucketOwner: String?
    public let service: S3ObjectStorageService
    public let allowsCloudflareNewFiles: Bool
    public var address: String { origin.string ?? "" }
    public var firstPrefix: String { root.joined(separator: "/") }
    public var serverName: String { (origin.host ?? "S3 server") + (origin.port.map { ":\($0)" } ?? "") }
    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }

    public init(endpoint: String, bucket: String, prefix: String, region: String, expectedBucketOwner: String? = nil,
                service: S3ObjectStorageService = .compatible, allowingCloudflareNewFiles: Bool = false) throws {
        guard !allowingCloudflareNewFiles || service == .cloudflare && expectedBucketOwner == nil else {
            throw S3Failure.uploadUnavailable
        }
        let region = try Self.signingRegion(region, for: service)
        let address = switch service {
        case .compatible, .cloudflare: endpoint
        case .amazon: "https://" + Self.amazonHost(in: region)
        case .backblaze: "https://s3.\(region).backblazeb2.com"
        case .wasabi: region == "us-east-1" ? "https://s3.wasabisys.com" : "https://s3.\(region).wasabisys.com"
        case .digitalOcean: "https://\(region).digitaloceanspaces.com"
        case .hetzner: "https://\(region).your-objectstorage.com"
        case .scaleway: "https://s3.\(region).scw.cloud"
        }
        guard let server = try? WebDAVServer(address: address), server.path.isEmpty,
              let url = try? server.originURL(), let origin = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let host = origin.percentEncodedHost, !host.isEmpty,
              host.utf8.allSatisfy({ NativeOAuthPKCE.isUnreserved($0) || [58, 91, 93].contains($0) }) else {
            throw service == .cloudflare ? S3Failure.invalidR2Endpoint : S3Failure.invalidEndpoint
        }
        if service == .cloudflare {
            let labels = host.split(separator: ".", omittingEmptySubsequences: false)
            let suffixes = ["r2.cloudflarestorage.com", "eu.r2.cloudflarestorage.com", "us.r2.cloudflarestorage.com", "fedramp.r2.cloudflarestorage.com"]
            guard origin.port == nil || origin.port == 443, let account = labels.first, account.utf8.count == 32,
                  account.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                  suffixes.contains(labels.dropFirst().joined(separator: ".")) else { throw S3Failure.invalidR2Endpoint }
        }
        let bucket = bucket.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let labels = Self.bucketLabels(bucket), service != .hetzner || labels.count == 1 else { throw S3Failure.invalidBucket }
        if let expectedBucketOwner {
            guard expectedBucketOwner.utf8.count == 12, expectedBucketOwner.utf8.allSatisfy({ (48...57).contains($0) })
            else { throw S3Failure.invalidBucketOwner }
            let reservedStart = ["xn--", "sthree-", "amzn-s3-demo-"]
            let reservedEnd = ["-s3alias", "--ol-s3", ".mrap", "--x-s3", "--table-s3"]
            let looksLikeIPAddress = labels.count == 4 && labels.allSatisfy { $0.utf8.allSatisfy { (48...57).contains($0) } }
            guard host == "s3.\(region).amazonaws.com", origin.port == nil || origin.port == 443, !looksLikeIPAddress,
                  !reservedStart.contains(where: bucket.hasPrefix), !reservedEnd.contains(where: bucket.hasSuffix)
            else { throw S3Failure.unsupportedUploadEndpoint }
        }
        guard !prefix.hasPrefix("/") else { throw S3Failure.invalidPrefix }
        let prefix = prefix.hasSuffix("/") ? String(prefix.dropLast()) : prefix
        let root = prefix.isEmpty ? [] : prefix.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard Self.validPrefix(root) else {
            throw S3Failure.invalidPrefix
        }
        self.origin = origin
        self.bucket = bucket
        self.region = region
        self.root = root
        self.expectedBucketOwner = expectedBucketOwner
        self.service = service
        allowsCloudflareNewFiles = allowingCloudflareNewFiles
    }

    /// Parses a plain bucket and folder URI. The connection still uses the
    /// independently selected service, endpoint, signing region and keys.
    public static func bucketAddress(_ input: String) throws -> (bucket: String, prefix: String)? {
        let address = input.trimmingCharacters(in: .newlines)
        guard address.prefix(5).lowercased() == "s3://" else { return nil }
        guard address.utf8.count <= 4_096 else { throw S3Failure.invalidBucketAddress }
        var path = address.dropFirst(5).split(separator: "/", omittingEmptySubsequences: false)
        guard let authority = path.first, bucketLabels(String(authority)) != nil else { throw S3Failure.invalidBucketAddress }
        let bucket = String(authority)
        path.removeFirst()
        if path.last?.isEmpty == true { path.removeLast() }
        var parts: [String] = []
        for value in path {
            // Only RFC 3986 path-segment characters precede percent decoding.
            guard value.utf8.allSatisfy({ NativeOAuthPKCE.isUnreserved($0) || percentEncodedPathCharacters.contains($0) }),
                  let decoded = value.removingPercentEncoding else { throw S3Failure.invalidBucketAddress }
            parts.append(decoded)
        }
        guard validPrefix(parts) else { throw S3Failure.invalidBucketAddress }
        return (bucket, parts.joined(separator: "/"))
    }

    private static let percentEncodedPathCharacters = Set("%!$&'()*+,;=:@".utf8)

    static func signingRegion(_ text: String, for service: S3ObjectStorageService) throws -> String {
        let region = service == .cloudflare ? "auto" : text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...48).contains(region.utf8.count), region.utf8.allSatisfy(Self.regionByte),
              service.usesCustomEndpoint || region.first != "-" && region.last != "-",
              service.supportedRegions?.contains(region) != false else { throw S3Failure.invalidRegion }
        return region
    }

    static func amazonHost(in region: String) -> String { "s3.\(region).amazonaws.com" }

    static func validBucketName(_ name: String) -> Bool { bucketLabels(name) != nil }

    private static func bucketLabels(_ name: String) -> [Substring]? {
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        guard (3...63).contains(name.utf8.count), labels.allSatisfy({ label in
            !label.isEmpty && label.first != "-" && label.last != "-" && label.utf8.allSatisfy(Self.regionByte)
        }) else { return nil }
        return labels
    }

    private static func validPrefix(_ parts: [String]) -> Bool {
        parts.count <= 32 && parts.allSatisfy(validComponent) && prefix(parts).utf8.count <= 1_024
    }

    private static func regionByte(_ byte: UInt8) -> Bool { (97...122).contains(byte) || (48...57).contains(byte) || byte == 45 }

    static func validComponent(_ text: String) -> Bool {
        !text.isEmpty && text != "." && text != ".." && !text.contains("/") && !text.contains("\\")
            && !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    static func prefix(_ components: [String]) -> String {
        components.isEmpty ? "" : components.joined(separator: "/") + "/"
    }

    func url(objectKey: String?, query: [URLQueryItem]) throws -> (url: URL, host: String) {
        var route = origin
        let object = objectKey.map { "/" + S3SignatureV4.encode($0, keepingSlashes: true) }
        if service == .hetzner {
            guard let regionalHost = origin.host else { throw S3Failure.invalidEndpoint }
            route.host = bucket + "." + regionalHost
            route.percentEncodedPath = object ?? "/"
        } else {
            let backblazeVersionList = service == .backblaze && objectKey == nil
                && query.contains(.init(name: "versions", value: ""))
            route.percentEncodedPath = "/" + bucket + (object ?? (backblazeVersionList ? "/" : ""))
        }
        let canonicalQuery = query.map { S3SignatureV4.encode($0.name) + "=" + S3SignatureV4.encode($0.value ?? "") }.sorted().joined(separator: "&")
        route.percentEncodedQuery = canonicalQuery.isEmpty ? nil : canonicalQuery
        guard let url = route.url, let host = route.percentEncodedHost else { throw S3Failure.invalidEndpoint }
        return (url, host + (route.port.map { ":\($0)" } ?? ""))
    }
}

@_spi(ApplicationOwnership)
public struct S3AccessKey: Sendable, CustomDebugStringConvertible, CustomReflectable {
    let id: String
    let secret: String
    let token: String?
    public var debugDescription: String { "<S3 access key>" }
    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }

    public init(id: String, secret: String, sessionToken: String) throws {
        guard (1...128).contains(id.utf8.count), id.utf8.allSatisfy(NativeOAuthPKCE.isUnreserved),
              (8...256).contains(secret.utf8.count), secret.utf8.allSatisfy({ (33...126).contains($0) }),
              sessionToken.utf8.count <= 4_096, sessionToken.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw S3Failure.invalidCredentials
        }
        self.id = id
        self.secret = secret
        token = sessionToken.isEmpty ? nil : sessionToken
    }
}

enum S3SignatureV4 {
    static func encode(_ text: String, keepingSlashes: Bool = false) -> String {
        let digits = Array("0123456789ABCDEF".utf8)
        var result: [UInt8] = []
        for byte in text.utf8 {
            if NativeOAuthPKCE.isUnreserved(byte) || keepingSlashes && byte == 47 { result.append(byte) }
            else { result += [37, digits[Int(byte >> 4)], digits[Int(byte & 15)]] }
        }
        return String(decoding: result, as: UTF8.self)
    }

    static func sign(_ method: String, url: URL, host: String, region: String, access: S3AccessKey,
                     headers: [String: String] = [:], body: Data? = nil, bodyDigest: Data? = nil, now: Date,
                     scalewayProjectID: UUID? = nil) throws -> URLRequest {
        guard bodyDigest.map({ $0.count == 32 && body == nil }) != false,
              let route = URLComponents(url: url, resolvingAgainstBaseURL: false), route.scheme == "https" else {
            throw S3Failure.invalidEndpoint
        }
        var credentialID = access.id
        if let projectID = scalewayProjectID {
            guard host == "s3.\(region).scw.cloud", route.host == host, route.port == nil || route.port == 443
            else { throw S3Failure.invalidEndpoint }
            credentialID += "@" + projectID.uuidString.lowercased()
        }
        let date = DateFormatter()
        date.locale = Locale(identifier: "en_US_POSIX")
        date.calendar = Calendar(identifier: .gregorian)
        date.timeZone = TimeZone(secondsFromGMT: 0)
        date.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        let stamp = date.string(from: now)
        let day = String(stamp.prefix(8))
        let bodyHash = bodyDigest.map { hex($0) } ?? hex(SHA256.hash(data: body ?? Data()))
        var signed = headers
        signed["host"] = host
        signed["x-amz-date"] = stamp
        signed["x-amz-content-sha256"] = bodyHash
        signed["x-amz-security-token"] = access.token
        let names = signed.keys.sorted().joined(separator: ";")
        let canonicalHeaders = signed.keys.sorted().map { $0 + ":" + signed[$0, default: ""] + "\n" }.joined()
        let canonical = [method, route.percentEncodedPath, route.percentEncodedQuery ?? "", canonicalHeaders, names, bodyHash].joined(separator: "\n")
        let scope = "\(day)/\(region)/s3/aws4_request"
        let algorithm = "AWS4-HMAC-SHA256"
        let dataToSign = [algorithm, stamp, scope, hex(SHA256.hash(data: Data(canonical.utf8)))].joined(separator: "\n")
        let key = [day, region, "s3", "aws4_request"].reduce(Data(("AWS4" + access.secret).utf8)) { previous, label in
            mac(label, key: previous)
        }
        let signature = hex(mac(dataToSign, key: key))
        var result = URLRequest(url: url)
        result.httpMethod = method
        result.httpBody = body
        for (field, value) in signed { result.setValue(value, forHTTPHeaderField: field) }
        result.setValue("\(algorithm) Credential=\(credentialID)/\(scope),SignedHeaders=\(names),Signature=\(signature)",
                        forHTTPHeaderField: "Authorization")
        return result
    }

    private static func mac(_ string: String, key: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data(string.utf8), using: SymmetricKey(data: key)))
    }

    private static func hex(_ bytes: some Sequence<UInt8>) -> String { bytes.map { String(format: "%02x", $0) }.joined() }
}
