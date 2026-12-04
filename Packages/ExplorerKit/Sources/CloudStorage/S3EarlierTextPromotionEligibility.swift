import Foundation

@_spi(ApplicationOwnership)
public enum S3EarlierTextPromotionFailure: Error, Equatable, Sendable {
    case unavailable, changed, versioning, ownership, objectLock, acl, tags, annotations, metadata, identicalText
    case historyChanged, lifecycle, unsupportedTag, awaitingReview, receiptUnavailable, capacityReached

    public var userMessage: String {
        switch self {
        case .unavailable: "This S3 session or version cannot make earlier text current."
        case .changed, .historyChanged: "The object or its version history changed. Refresh and reopen Version History."
        case .versioning: "This action needs a bucket with versioning enabled."
        case .ownership, .acl: "Traverse could not verify bucket ownership and access for both versions."
        case .objectLock: "Traverse could not confirm that the bucket has no Object Lock configuration."
        case .lifecycle: "This action needs a bucket without lifecycle rules."
        case .tags, .annotations, .metadata: "Both versions must be plain text without tags, annotations, or additional metadata."
        case .identicalText: "Both versions have the same text."
        case .unsupportedTag: "Traverse could not verify the content of both versions."
        case .awaitingReview: "Review the existing backup for this object in S3 Version Activity."
        case .receiptUnavailable: "Traverse could not access its private version backups. No new change can be submitted without one."
        case .capacityReached: "S3 version backup storage is full. Use S3 Version Activity in the connections and folders where you made changes."
        }
    }
}

enum S3EarlierTextPromotionEligibility {
    static let xmlLimit = 8 << 10
    static let headers = ["Content-Type", "x-amz-server-side-encryption", "x-amz-object-version-id", "x-amz-tagging-count",
        S3EarlierTextPromotionIntent.markerHeader]
    private static let supportedAMZFields: Set<String> = ["x-amz-id-2", "x-amz-request-id", "x-amz-version-id",
        "x-amz-delete-marker", "x-amz-storage-class", "x-amz-server-side-encryption", "x-amz-tagging-count"]
    private static let unsupportedHTTPFields: Set<String> = ["cache-control", "content-disposition", "content-language",
        "content-location", "content-range", "expires"]

    static func acceptsMIME(_ mime: String) -> Bool {
        ["text/plain", "text/plain;charset=utf-8", "text/plain; charset=utf-8"].contains(mime)
    }

    static func canonicalOwner(_ id: String) -> Bool {
        id.utf8.count == 64 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func checkPlainObject(_ reply: BoundedProviderHTTPS.Reply, marker: String? = nil,
                                 markerHeader: String = S3EarlierTextPromotionIntent.markerHeader) throws -> String {
        guard let names = reply.observedHeaderNames, names.isDisjoint(with: unsupportedHTTPFields),
              names.allSatisfy({ !$0.hasPrefix("x-amz-") || supportedAMZFields.contains($0) || (marker != nil && $0 == markerHeader) }),
              names.contains(markerHeader) == (marker != nil), reply.headers[markerHeader] == marker,
              names.contains("x-amz-storage-class") == (reply.headers["x-amz-storage-class"] != nil),
              names.contains("x-amz-tagging-count") == (reply.headers["x-amz-tagging-count"] != nil),
              names.contains("content-encoding") == (reply.headers["Content-Encoding"] != nil),
              reply.headers["x-amz-server-side-encryption"] == "AES256",
              reply.headers["x-amz-storage-class"].map({ $0 == "STANDARD" }) != false,
              reply.headers["x-amz-tagging-count"].map({ $0 == "0" }) != false,
              reply.headers["Content-Encoding"].map({ $0 == "identity" }) != false,
              let mime = reply.headers["Content-Type"], acceptsMIME(mime)
        else { throw S3EarlierTextPromotionFailure.metadata }
        return mime
    }

    static func recognizesConditionalWriteRefusal(_ reply: BoundedProviderHTTPS.Reply, key: String, bucket: String) -> Bool {
        let code = switch reply.status {
        case 404: "NoSuchKey"
        case 409: "ConditionalRequestConflict"
        case 412: "PreconditionFailed"
        default: ""
        }
        guard !code.isEmpty, reply.headers["x-amz-request-charged"] == nil,
              let error = try? parse(reply.body, root: "Error", nodes: [
                  "Error": ["Code", "Message", "RequestId", "HostId", "BucketName", "Resource", "Key", "Condition"],
              ], allowsEmptyNamespace: true, failure: S3AWSOriginalTextSaveFailure.changed) else { return false }
        let fields = error.fields
        return fields[["Error", "Code"]] == code
            && fields[["Error", "Key"]].map { $0.utf8.elementsEqual(key.utf8) } != false
            && fields[["Error", "BucketName"]].map { $0 == bucket } != false
            && fields[["Error", "Condition"]].map { $0.lowercased() == "if-match" } != false
    }

    static func requireOwnerEnforced(_ reply: BoundedProviderHTTPS.Reply) throws {
        let failure = S3EarlierTextPromotionFailure.ownership
        guard reply.status == 200, reply.headers["x-amz-request-charged"] == nil else { throw failure }
        let fields = try parse(reply.body, root: "OwnershipControls", nodes: ["OwnershipControls": ["Rule"], "Rule": ["ObjectOwnership"]],
                               failure: failure).fields
        guard fields[["OwnershipControls", "Rule", "ObjectOwnership"]] == "BucketOwnerEnforced" else { throw failure }
    }

    static func requireNoObjectLock(_ reply: BoundedProviderHTTPS.Reply, bucket: String? = nil) throws {
        try requireAbsentConfiguration(reply, code: "ObjectLockConfigurationNotFoundError", bucket: bucket,
                                       failure: S3EarlierTextPromotionFailure.objectLock)
    }

    static func requireNoLifecycle(_ reply: BoundedProviderHTTPS.Reply, bucket: String? = nil) throws {
        try requireAbsentConfiguration(reply, code: "NoSuchLifecycleConfiguration", bucket: bucket,
                                       failure: S3EarlierTextPromotionFailure.lifecycle)
    }

    static func requireAbsentConfiguration(_ reply: BoundedProviderHTTPS.Reply, code: String, bucket: String?,
                                           failure: any Error) throws {
        guard reply.status == 404, reply.headers["x-amz-request-charged"] == nil else { throw failure }
        let fields = try parse(reply.body, root: "Error", nodes: ["Error": ["Code", "Message", "RequestId", "HostId", "BucketName", "Resource"]],
                               allowsEmptyNamespace: true, failure: failure).fields
        guard fields[["Error", "Code"]] == code else { throw failure }
        if let bucket, let reported = fields[["Error", "BucketName"]], reported != bucket { throw failure }
    }

    static func canonicalACL(_ reply: BoundedProviderHTTPS.Reply, version: String) throws -> String {
        try canonicalOwnerOnlyACL(reply, version: version, failure: S3EarlierTextPromotionFailure.acl)
    }

    static func canonicalOwnerOnlyACL(_ reply: BoundedProviderHTTPS.Reply, version: String?, failure: any Error) throws -> String {
        guard reply.status == 200, reply.headers["x-amz-version-id"] == version,
              reply.headers["x-amz-request-charged"] == nil else { throw failure }
        let base = "AccessControlPolicy"
        let parsed = try parse(reply.body, root: base, nodes: [base: ["Owner", "AccessControlList"],
            "Owner": ["ID", "DisplayName"], "AccessControlList": ["Grant"], "Grant": ["Grantee", "Permission"],
            "Grantee": ["ID", "DisplayName", "Type"]], allowsEmptyNamespace: true, failure: failure)
        let fields = parsed.fields
        let grant = [base, "AccessControlList", "Grant"]
        let type = fields[grant + ["Grantee", "Type"]]
        guard let owner = fields[[base, "Owner", "ID"]], canonicalOwner(owner),
              type == "CanonicalUser" || (type == nil && parsed.canonicalGranteeAttribute),
              fields[grant + ["Permission"]] == "FULL_CONTROL", fields[grant + ["Grantee", "ID"]] == owner
        else { throw failure }
        return owner
    }

    static func requireEmptyAnnotations(_ reply: BoundedProviderHTTPS.Reply, bucket: String, key: String, version: String) throws {
        let failure = S3EarlierTextPromotionFailure.annotations
        guard reply.status == 200, reply.headers["x-amz-object-version-id"] == version,
              reply.headers["x-amz-request-charged"] == nil else { throw failure }
        let root = "ListObjectAnnotationsOutput"
        let fields = try parse(reply.body, root: root, nodes: [root: ["Annotations", "Bucket", "Key", "AnnotationPrefix",
            "MaxAnnotationResults", "AnnotationCount", "ContinuationToken", "NextContinuationToken"], "Annotations": []],
            allowsEmptyNamespace: true, failure: failure).fields
        guard fields[[root, "Bucket"]] == bucket,
              fields[[root, "Key"]].map({ $0.utf8.elementsEqual(key.utf8) }) == true,
              fields[[root, "AnnotationCount"]] == "0", fields[[root, "MaxAnnotationResults"]] == "1",
              ["AnnotationPrefix", "ContinuationToken", "NextContinuationToken"].allSatisfy({ fields[[root, $0], default: ""].isEmpty })
        else { throw failure }
    }

    static func copyTag(_ reply: BoundedProviderHTTPS.Reply) throws -> WebDAVETag {
        let failure = S3EarlierTextPromotionFailure.changed
        let root = "CopyObjectResult"
        guard reply.status == 200, reply.headers["x-amz-request-charged"] == nil else { throw failure }
        // A 200 with an Error document, a partial XML stream, or an
        // unrecognized result leaves the submitted operation unsettled.
        let fields = try parse(reply.body, root: root, nodes: [root: ["ETag", "LastModified", "ChecksumType", "ChecksumCRC32",
            "ChecksumCRC32C", "ChecksumCRC64NVME", "ChecksumSHA1", "ChecksumSHA256", "ChecksumSHA512", "ChecksumMD5",
            "ChecksumXXHASH64", "ChecksumXXHASH3", "ChecksumXXHASH128"]], allowsEmptyNamespace: true, failure: failure).fields
        guard let raw = fields[[root, "ETag"]], let tag = WebDAVETag(raw), tag.isStrong,
              let date = fields[[root, "LastModified"]],
              (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(date)) != nil
                  || (try? Date.ISO8601FormatStyle().parse(date)) != nil else { throw failure }
        return tag
    }

    private static func parse(_ data: Data, root: String, nodes: [String: Set<String>], allowsEmptyNamespace: Bool = false,
                              failure: any Error) throws -> Projection {
        guard !data.isEmpty, data.count <= xmlLimit else { throw failure }
        let projection = Projection(root: root, nodes: nodes, allowsEmptyNamespace: allowsEmptyNamespace)
        do { try S3Listing.parseXML(data, projecting: projection) }
        catch is CancellationError { throw CancellationError() }
        catch { throw failure }
        guard projection.finished else { throw failure }
        return projection
    }

    private final class Projection: NSObject, XMLParserDelegate {
        let root: String
        let nodes: [String: Set<String>]
        let allowsEmptyNamespace: Bool
        private var namespace: String?
        private var path: [String] = []
        private var seen = Set<[String]>()
        private var value = ""
        private(set) var fields: [[String]: String] = [:]
        private(set) var canonicalGranteeAttribute = false
        private(set) var finished = false

        init(root: String, nodes: [String: Set<String>], allowsEmptyNamespace: Bool) {
            self.root = root; self.nodes = nodes; self.allowsEmptyNamespace = allowsEmptyNamespace
        }

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String]) {
            let canonicalGrantee = name == "Grantee" && attributes == ["xsi:type": "CanonicalUser"]
            guard !finished, !Task.isCancelled, path.count < 6, attributes.isEmpty || canonicalGrantee
            else { parser.abortParsing(); return }
            if let parent = path.last {
                guard namespace == (namespaceURI ?? ""), nodes[parent]?.contains(name) == true else { parser.abortParsing(); return }
            } else {
                guard name == root, namespaceURI == S3Listing.namespace || (allowsEmptyNamespace && (namespaceURI ?? "").isEmpty)
                else { parser.abortParsing(); return }
                namespace = namespaceURI ?? ""
            }
            path.append(name)
            guard seen.insert(path).inserted else { parser.abortParsing(); return }
            if canonicalGrantee { canonicalGranteeAttribute = true }
            value = ""
        }

        func parser(_ parser: XMLParser, foundCharacters text: String) {
            guard let element = path.last, nodes[element] == nil else {
                if !text.utf8.allSatisfy({ [9, 10, 13, 32].contains($0) }) { parser.abortParsing() }
                return
            }
            guard value.utf8.count + text.utf8.count <= 1_024 else { parser.abortParsing(); return }
            value.append(text)
        }

        func parser(_ parser: XMLParser, foundCDATA data: Data) { parser.abortParsing() }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            guard path.last == name else { parser.abortParsing(); return }
            if nodes[name] == nil { fields[path] = value }
            path.removeLast()
            if path.isEmpty { finished = true }
        }
    }
}
