import Foundation
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage

struct S3Listing {
    struct Object {
        let key: String
        let size: Int64
        let tag: WebDAVETag?
        let modified: Date?
        let isArchived: Bool
        let storageClass: String?
    }

    let objects: [Object]
    let prefixes: [String]
    let continuation: String?

    static let pageSize = 100
    static let maximumBytes = 512 << 10
    static let namespace = "http://s3.amazonaws.com/doc/2006-03-01/"

    static func decode(_ data: Data, bucket: String, prefix: String, grouped: Bool = true) throws -> Self {
        let projection = S3ListingParser()
        try parseXML(data, projecting: projection)
        guard projection.finished, projection.root["Name"] == bucket,
              projection.root["EncodingType"] == "url", let offeredPrefix = projection.root["Prefix"],
              decodedKey(offeredPrefix)?.utf8.elementsEqual(prefix.utf8) == true else { throw S3Failure.unexpectedReply }
        if grouped {
            guard projection.root["Delimiter"].flatMap(decodedKey) == "/" else { throw S3Failure.unexpectedReply }
        } else {
            guard projection.root["Delimiter"] == nil, projection.prefixes.isEmpty else { throw S3Failure.unexpectedReply }
        }
        guard projection.objects.count + projection.prefixes.count <= pageSize else { throw S3Failure.responseLimit }

        let token = projection.root["NextContinuationToken"]
        switch projection.root["IsTruncated"] {
        case "true":
            guard let token, (1...4_096).contains(token.utf8.count), token.utf8.allSatisfy({ (33...126).contains($0) }) else {
                throw S3Failure.unexpectedReply
            }
        case "false":
            guard token == nil else { throw S3Failure.unexpectedReply }
        default: throw S3Failure.unexpectedReply
        }
        return .init(objects: projection.objects, prefixes: projection.prefixes, continuation: token)
    }

    static func parseXML(_ data: Data, projecting projection: any XMLParserDelegate) throws {
        guard data.count <= maximumBytes else { throw S3Failure.responseLimit }
        guard !data.isEmpty, !data.contains(0), let text = String(data: data, encoding: .utf8), !text.contains("<!DOCTYPE") else {
            throw S3Failure.unexpectedReply
        }
        let prolog = text.drop(while: { $0 == "\u{feff}" || $0.isWhitespace }).prefix(256)
        if prolog.hasPrefix("<?xml ") {
            guard let end = prolog.range(of: "?>") else { throw S3Failure.unexpectedReply }
            let declaration = prolog[..<end.lowerBound].lowercased()
            if let encoding = declaration.range(of: "encoding"), declaration[encoding.upperBound...].range(
                of: #"^\s*=\s*(?:"utf-8"|'utf-8')"#, options: .regularExpression) == nil { throw S3Failure.unexpectedReply }
        }

        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = projection
        let parsed = parser.parse()
        try Task.checkCancellation()
        guard parsed else { throw S3Failure.unexpectedReply }
    }

    fileprivate static func decodedKey(_ text: String) -> String? {
        guard text.utf8.count <= 3 * 1_024, text.utf8.allSatisfy({ (33...126).contains($0) }),
              let key = text.removingPercentEncoding, key.utf8.count <= 1_024 else { return nil }
        return key
    }
}

@_spi(ApplicationOwnership)
public struct S3BucketVersioning: Equatable, Sendable {
    public enum State: String, Equatable, Sendable {
        case neverEnabled
        case enabled = "Enabled"
        case suspended = "Suspended"
    }

    public enum MFADelete: String, Equatable, Sendable {
        case enabled = "Enabled"
        case disabled = "Disabled"
    }

    public let state: State
    public let mfaDelete: MFADelete?
    static let maximumBytes = 4 << 10

    static func decode(_ data: Data) throws -> Self {
        guard data.count <= maximumBytes else { throw S3Failure.responseLimit }
        let projection = Parser()
        try S3Listing.parseXML(data, projecting: projection)
        guard projection.finished else { throw S3Failure.unexpectedReply }
        return .init(state: projection.state ?? .neverEnabled, mfaDelete: projection.mfaDelete)
    }

    private final class Parser: NSObject, XMLParserDelegate {
        private var insideRoot = false
        private var field: String?
        private var value = ""
        private(set) var finished = false
        private(set) var state: State?
        private(set) var mfaDelete: MFADelete?

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String]) {
            guard namespaceURI == S3Listing.namespace, attributes.isEmpty, !finished, field == nil else {
                parser.abortParsing(); return
            }
            if insideRoot {
                guard ["Status", "MfaDelete", "MFADelete"].contains(name) else { parser.abortParsing(); return }
                field = name
            } else {
                guard name == "VersioningConfiguration" else { parser.abortParsing(); return }
                insideRoot = true
            }
        }

        func parser(_ parser: XMLParser, foundCharacters text: String) {
            if field != nil { value += text }
            else if text.utf8.contains(where: { ![9, 10, 13, 32].contains($0) }) { parser.abortParsing() }
        }

        func parser(_ parser: XMLParser, foundCDATA data: Data) { parser.abortParsing() }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            guard let field else { finished = true; return }
            let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if field == "Status" {
                guard state == nil, let status = State(rawValue: text), status != .neverEnabled else {
                    parser.abortParsing(); return
                }
                state = status
            } else {
                guard mfaDelete == nil, let status = MFADelete(rawValue: text) else { parser.abortParsing(); return }
                mfaDelete = status
            }
            self.field = nil
            value = ""
        }
    }
}

@_spi(ApplicationOwnership)
public struct S3BucketPublicAccess: Equatable, Sendable {
    public let blocksNewPublicACLs: Bool
    public let ignoresPublicACLs: Bool
    public let blocksNewPublicPolicies: Bool
    public let restrictsPublicBuckets: Bool

    static let maximumBytes = 4 << 10

    static func decode(_ data: Data) throws -> Self {
        guard data.count <= maximumBytes else { throw S3Failure.responseLimit }
        let projection = Parser()
        try S3Listing.parseXML(data, projecting: projection)
        let fields = projection.values
        guard projection.finished,
              let blocks = fields["BlockPublicAcls"], let ignores = fields["IgnorePublicAcls"],
              let policies = fields["BlockPublicPolicy"], let restricts = fields["RestrictPublicBuckets"]
        else { throw S3Failure.unexpectedReply }
        return .init(blocksNewPublicACLs: blocks, ignoresPublicACLs: ignores,
            blocksNewPublicPolicies: policies, restrictsPublicBuckets: restricts)
    }

    private final class Parser: NSObject, XMLParserDelegate {
        private let root = "PublicAccessBlockConfiguration"
        private let fields: Set<String> = ["BlockPublicAcls", "IgnorePublicAcls", "BlockPublicPolicy", "RestrictPublicBuckets"]
        private var namespace: String?
        private var field: String?
        private var value = ""
        private(set) var values: [String: Bool] = [:]
        private(set) var finished = false

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String]) {
            let uri = namespaceURI ?? ""
            guard !finished, attributes.isEmpty, field == nil else { parser.abortParsing(); return }
            if let namespace {
                guard uri == namespace, fields.contains(name), values[name] == nil else { parser.abortParsing(); return }
                field = name
            } else {
                guard name == root, uri.isEmpty || uri == S3Listing.namespace else { parser.abortParsing(); return }
                namespace = uri
            }
        }

        func parser(_ parser: XMLParser, foundCharacters text: String) {
            if field != nil { value += text }
            else if text.utf8.contains(where: { ![9, 10, 13, 32].contains($0) }) { parser.abortParsing() }
        }

        func parser(_ parser: XMLParser, foundCDATA data: Data) { parser.abortParsing() }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            guard let field else { finished = name == root; return }
            switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "true": values[field] = true
            case "false": values[field] = false
            default: parser.abortParsing(); return
            }
            self.field = nil
            value = ""
        }
    }
}

@_spi(ApplicationOwnership)
public struct S3BucketEncryption: Equatable, Sendable {
    public enum Algorithm: String, Sendable {
        case s3Managed = "AES256"
        case kms = "aws:kms"
        case dualLayerKMS = "aws:kms:dsse"
    }

    public let algorithm: Algorithm?
    public let bucketKeyEnabled: Bool?
    public let blocksCustomerProvidedKeys: Bool?

    static let maximumBytes = 4 << 10

    static func decode(_ data: Data) throws -> Self {
        guard data.count <= maximumBytes else { throw S3Failure.responseLimit }
        let projection = Parser()
        try S3Listing.parseXML(data, projecting: projection)
        guard projection.finished, let report = projection.report else { throw S3Failure.unexpectedReply }
        return report
    }

    private final class Parser: NSObject, XMLParserDelegate {
        private enum Element: Hashable {
            case configuration, rule, defaultEncryption, algorithm, keyID, bucketKey, blockedTypes, encryptionType

            static func named(_ name: String, within parent: Self?) -> Self? {
                switch (parent, name) {
                case (nil, "ServerSideEncryptionConfiguration"): .configuration
                case (.configuration, "Rule"): .rule
                case (.rule, "ApplyServerSideEncryptionByDefault"): .defaultEncryption
                case (.defaultEncryption, "SSEAlgorithm"): .algorithm
                case (.defaultEncryption, "KMSMasterKeyID"), (.defaultEncryption, "KMSKeyID"): .keyID
                case (.rule, "BucketKeyEnabled"): .bucketKey
                case (.rule, "BlockedEncryptionTypes"): .blockedTypes
                case (.blockedTypes, "EncryptionType"): .encryptionType
                default: nil
                }
            }
        }

        private var namespace: String?
        private var stack: [Element] = []
        private var seen: Set<Element> = []
        private var value = ""
        private var algorithm: Algorithm?
        private var bucketKey: Bool?
        private var blocked: Bool?
        private(set) var finished = false

        var report: S3BucketEncryption? {
            guard algorithm != nil || bucketKey != nil || blocked != nil else { return nil }
            return .init(algorithm: algorithm, bucketKeyEnabled: bucketKey, blocksCustomerProvidedKeys: blocked)
        }

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String]) {
            let uri = namespaceURI ?? ""
            guard !finished, attributes.isEmpty, uri == (namespace ?? uri), uri.isEmpty || uri == S3Listing.namespace,
                  let element = Element.named(name, within: stack.last), seen.insert(element).inserted else {
                parser.abortParsing(); return
            }
            namespace = uri
            stack.append(element)
            value = ""
        }

        func parser(_ parser: XMLParser, foundCharacters text: String) {
            switch stack.last {
            case .algorithm, .bucketKey, .encryptionType: value += text
            case .keyID: break
            default:
                if text.utf8.contains(where: { ![9, 10, 13, 32].contains($0) }) { parser.abortParsing() }
            }
        }

        func parser(_ parser: XMLParser, foundCDATA data: Data) { parser.abortParsing() }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
            switch stack.popLast() {
            case .algorithm:
                guard let identified = Algorithm(rawValue: text) else { parser.abortParsing(); return }
                algorithm = identified
            case .bucketKey:
                switch text.lowercased() {
                case "true", "1": bucketKey = true
                case "false", "0": bucketKey = false
                default: parser.abortParsing()
                }
            case .encryptionType:
                switch text {
                case "SSE-C": blocked = true
                case "NONE": blocked = false
                default: parser.abortParsing()
                }
            case .defaultEncryption:
                if algorithm == nil || (seen.contains(.keyID) && algorithm == .s3Managed) { parser.abortParsing() }
            case .configuration: finished = true
            default: break
            }
            value = ""
        }
    }
}

@_spi(ApplicationOwnership)
public struct S3BucketCatalog: Equatable, Sendable {
    public let names: [String]
    public let isPartial: Bool

    static let maximumRows = 100
    static let maximumBytes = 64 << 10

    static func decode(_ data: Data, in region: String) throws -> Self {
        guard data.count <= maximumBytes else { throw S3Failure.responseLimit }
        let projection = Parser(region: region)
        try S3Listing.parseXML(data, projecting: projection)
        guard projection.finished, projection.foundBuckets else { throw S3Failure.unexpectedReply }
        return .init(names: projection.names.sorted(), isPartial: projection.continued || projection.omitted)
    }

    private final class Parser: NSObject, XMLParserDelegate {
        private struct Element {
            let name: String
            var text = ""
            var hasChildren = false
        }

        private let region: String
        private let root = "ListAllMyBucketsResult"
        private var stack: [Element] = []
        private var rows: Set<String> = []
        private var bucket: [String: String] = [:]
        private(set) var finished = false
        private(set) var foundBuckets = false
        private(set) var continued = false
        private(set) var omitted = false
        private(set) var names: [String] = []

        init(region: String) { self.region = region }

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String]) {
            guard !Task.isCancelled, stack.count < 8, !finished,
                  !stack.isEmpty || (namespaceURI == S3Listing.namespace && name == root)
            else { parser.abortParsing(); return }
            if let parent = stack.indices.last { stack[parent].hasChildren = true }
            stack.append(.init(name: namespaceURI == S3Listing.namespace ? name : ""))
        }

        func parser(_ parser: XMLParser, foundCharacters text: String) {
            guard let index = stack.indices.last, ["Name", "BucketRegion", "ContinuationToken"].contains(stack[index].name) else { return }
            guard stack[index].text.utf8.count + text.utf8.count <= 4_096 else { parser.abortParsing(); return }
            stack[index].text += text
        }

        func parser(_ parser: XMLParser, foundCDATA data: Data) {
            guard let text = String(data: data, encoding: .utf8) else { parser.abortParsing(); return }
            self.parser(parser, foundCharacters: text)
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            guard let element = stack.popLast() else { parser.abortParsing(); return }
            switch stack.map(\.name) {
            case [root, "Buckets", "Bucket"] where ["Name", "BucketRegion"].contains(element.name):
                guard !element.hasChildren, bucket.updateValue(element.text, forKey: element.name) == nil
                else { parser.abortParsing(); return }
            case [root, "Buckets"] where element.name == "Bucket":
                guard let name = bucket["Name"], !name.isEmpty, rows.count < S3BucketCatalog.maximumRows,
                      rows.insert(name).inserted, bucket["BucketRegion"].map({ $0 == region }) != false
                else { parser.abortParsing(); return }
                if S3BucketTarget.validBucketName(name) { names.append(name) }
                else { omitted = true }
                bucket.removeAll(keepingCapacity: true)
            case [root] where element.name == "Buckets":
                guard !foundBuckets else { parser.abortParsing(); return }
                foundBuckets = true
            case [root] where element.name == "ContinuationToken":
                guard !continued, !element.hasChildren, !element.text.isEmpty else { parser.abortParsing(); return }
                continued = true
            case [] where element.name == root: finished = true
            default: break
            }
        }
    }
}

struct S3CopyResult {
    static let maximumBytes = 16 << 10

    static func tag(in reply: Data) throws -> WebDAVETag {
        guard reply.count <= maximumBytes else { throw S3Failure.responseLimit }
        let projection = Parser()
        try S3Listing.parseXML(reply, projecting: projection)
        guard projection.finished, let tag = WebDAVETag(projection.tag), tag.isStrong else { throw S3Failure.unexpectedReply }
        return tag
    }

    private final class Parser: NSObject, XMLParserDelegate {
        private var depth = 0
        private var readsTag = false
        private var sawTag = false
        private(set) var finished = false
        private(set) var tag = ""

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String]) {
            guard !Task.isCancelled, !finished, depth < 2, namespaceURI == S3Listing.namespace, name != "Error",
                  depth > 0 || name == "CopyObjectResult" else { parser.abortParsing(); return }
            if depth == 1, name == "ETag" {
                guard !sawTag else { parser.abortParsing(); return }
                sawTag = true
                readsTag = true
            }
            depth += 1
        }

        func parser(_ parser: XMLParser, foundCharacters text: String) {
            guard readsTag else { return }
            guard tag.utf8.count + text.utf8.count <= 1_024 else { parser.abortParsing(); return }
            tag += text
        }

        func parser(_ parser: XMLParser, foundCDATA data: Data) {
            guard let text = String(data: data, encoding: .utf8) else { parser.abortParsing(); return }
            self.parser(parser, foundCharacters: text)
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            readsTag = false
            depth -= 1
            if depth == 0 { finished = true }
        }
    }
}

private final class S3ListingParser: NSObject, XMLParserDelegate {
    private static let header = Set(["Name", "Prefix", "Delimiter", "EncodingType", "IsTruncated", "NextContinuationToken"])
    private static let objectFields = Set(["Key", "Size", "ETag", "LastModified", "StorageClass"])

    private struct Element {
        let name: String
        var text = ""
        var children = 0
    }

    private var stack: [Element] = []
    private var entry: [String: String] = [:]
    private var elements = 0
    private(set) var finished = false
    private(set) var root: [String: String] = [:]
    private(set) var objects: [S3Listing.Object] = []
    private(set) var prefixes: [String] = []

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                attributes: [String: String]) {
        elements += 1
        guard !Task.isCancelled, stack.count < 16, elements <= 3_000, !finished else { parser.abortParsing(); return }
        if stack.isEmpty, namespaceURI != S3Listing.namespace || name != "ListBucketResult" { parser.abortParsing(); return }
        if let parent = stack.indices.last { stack[parent].children += 1 }
        stack.append(.init(name: namespaceURI == S3Listing.namespace ? name : ""))
    }

    func parser(_ parser: XMLParser, foundCharacters text: String) {
        guard let index = stack.indices.last, !stack[index].name.isEmpty else { return }
        guard stack[index].text.utf8.count + text.utf8.count <= 8_192 else { parser.abortParsing(); return }
        stack[index].text += text
    }

    func parser(_ parser: XMLParser, foundCDATA data: Data) {
        guard let text = String(data: data, encoding: .utf8) else { parser.abortParsing(); return }
        self.parser(parser, foundCharacters: text)
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        guard let element = stack.popLast() else { parser.abortParsing(); return }
        switch stack.map(\.name) {
        case ["ListBucketResult"] where Self.header.contains(element.name):
            guard element.children == 0, root.updateValue(element.text, forKey: element.name) == nil else { parser.abortParsing(); return }
        case ["ListBucketResult", "Contents"] where Self.objectFields.contains(element.name),
             ["ListBucketResult", "CommonPrefixes"] where element.name == "Prefix":
            guard element.children == 0, entry.updateValue(element.text, forKey: element.name) == nil else { parser.abortParsing(); return }
        case ["ListBucketResult"] where element.name == "Contents":
            guard let key = entry["Key"].flatMap(S3Listing.decodedKey), let bytes = entry["Size"], !bytes.isEmpty,
                  bytes.utf8.allSatisfy({ (48...57).contains($0) }), let size = Int64(bytes) else { parser.abortParsing(); return }
            let modified = entry["LastModified"].flatMap { date in
                (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(date))
                    ?? (try? Date.ISO8601FormatStyle().parse(date))
            }
            objects.append(.init(key: key, size: size, tag: entry["ETag"].flatMap(WebDAVETag.init), modified: modified,
                isArchived: entry["StorageClass"].map { ["GLACIER", "DEEP_ARCHIVE"].contains($0) } ?? false,
                storageClass: entry["StorageClass"]))
            entry.removeAll(keepingCapacity: true)
        case ["ListBucketResult"] where element.name == "CommonPrefixes":
            guard let key = entry["Prefix"].flatMap(S3Listing.decodedKey) else { parser.abortParsing(); return }
            prefixes.append(key)
            entry.removeAll(keepingCapacity: true)
        case [] where element.name == "ListBucketResult": finished = true
        default: break
        }
    }
}

struct S3VersionListing {
    struct Entry: Sendable {
        let version: String
        let date: Date?
        let isLatest: Bool
        let isDeleteMarker: Bool
        let size: Int64?
        let tag: WebDAVETag?
        let reportedStorageClass: String?
        var storageClass: S3VersionStorageClass? { reportedStorageClass.flatMap(S3VersionStorageClass.init(rawValue:)) }
        var isArchived: Bool { storageClass?.isGlacierArchive == true }
        var supportsBackblazeVersionRead: Bool { reportedStorageClass == nil || storageClass == .standard }
    }

    let entries: [Entry]
    let nextVersion: String?

    static func validVersion(_ value: String) -> Bool {
        (1...1_024).contains(value.utf8.count) && value.utf8.allSatisfy { (33...126).contains($0) }
    }

    fileprivate static func entry(_ fields: [String: String], isDeleteMarker: Bool) throws -> Entry {
        guard let version = fields["VersionId"], validVersion(version),
              let latest = fields["IsLatest"], latest == "true" || latest == "false" else { throw S3Failure.unexpectedReply }
        let date = fields["LastModified"].flatMap {
            (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse($0))
                ?? (try? Date.ISO8601FormatStyle().parse($0))
        }
        let size = fields["Size"].flatMap {
            !$0.isEmpty && $0.utf8.allSatisfy({ (48...57).contains($0) }) ? Int64($0) : nil
        }
        return .init(version: version, date: date, isLatest: latest == "true", isDeleteMarker: isDeleteMarker,
                     size: size, tag: fields["ETag"].flatMap(WebDAVETag.init),
                     reportedStorageClass: fields["StorageClass"])
    }

    static func decode(_ data: Data, bucket: String, key: String, after marker: String?,
                       requiringCursorEcho: Bool = false, maximumRows: Int = S3Listing.pageSize) throws -> Self {
        let projection = S3VersionListingParser()
        try S3Listing.parseXML(data, projecting: projection)
        let header = projection.header
        guard projection.finished, header["Name"] == bucket, header["EncodingType"] == "url",
              header["Prefix"].flatMap(S3Listing.decodedKey)?.utf8.elementsEqual(key.utf8) == true,
              header["KeyMarker"].map({ S3Listing.decodedKey($0)?.utf8.elementsEqual((marker == nil ? "" : key).utf8) == true }) != false,
              header["VersionIdMarker"].map({ $0 == (marker ?? "") }) != false,
              projection.rows.count <= maximumRows else { throw S3Failure.unexpectedReply }
        if requiringCursorEcho, marker != nil {
            guard header["KeyMarker"] != nil, header["VersionIdMarker"] != nil else { throw S3Failure.unexpectedReply }
        }
        var entries: [Entry] = [], seen = Set<String>()
        for row in projection.rows {
            guard let offeredKey = row.fields["Key"].flatMap(S3Listing.decodedKey), offeredKey.utf8.starts(with: key.utf8)
            else { throw S3Failure.unexpectedReply }
            guard offeredKey.utf8.elementsEqual(key.utf8) else { continue }
            let entry = try Self.entry(row.fields, isDeleteMarker: row.isDeleteMarker)
            guard seen.insert(entry.version).inserted else { throw S3Failure.unexpectedReply }
            entries.append(entry)
        }
        switch header["IsTruncated"] {
        case "false":
            guard header["NextKeyMarker"] == nil, header["NextVersionIdMarker"] == nil else { throw S3Failure.unexpectedReply }
            return .init(entries: entries, nextVersion: nil)
        case "true":
            guard let next = header["NextKeyMarker"].flatMap(S3Listing.decodedKey),
                  next.utf8.starts(with: key.utf8) else { throw S3Failure.unexpectedReply }
            guard next.utf8.elementsEqual(key.utf8) else {
                return .init(entries: entries, nextVersion: nil)
            }
            guard !entries.isEmpty, let version = header["NextVersionIdMarker"], validVersion(version), version != marker else {
                throw S3Failure.unexpectedReply
            }
            return .init(entries: entries, nextVersion: version)
        default: throw S3Failure.unexpectedReply
        }
    }
}

struct S3DeletedObjectListing {
    static let maximumPages = 4

    struct Cursor: Hashable, Sendable {
        let keyBytes: Data
        let version: String?

        var query: [URLQueryItem] {
            [.init(name: "key-marker", value: String(decoding: keyBytes, as: UTF8.self))]
                + (version.map { [.init(name: "version-id-marker", value: $0)] } ?? [])
        }
    }

    struct Page {
        struct Entry {
            let key: String
            let version: S3VersionListing.Entry
        }

        let entries: [Entry]
        let next: Cursor?
    }

    struct Row {
        let key: String
        let name: String
        let deletion: S3VersionListing.Entry
        let deletedAt: Date
        let earlier: S3VersionListing.Entry?
    }

    let rows: [Row]
    let isIncomplete: Bool

    static func decodePage(_ data: Data, bucket: String, prefix: String, after: Cursor?) throws -> Page {
        let projection = S3VersionListingParser()
        try S3Listing.parseXML(data, projecting: projection)
        let header = projection.header
        let markerKey = header["KeyMarker"].flatMap(S3Listing.decodedKey).map { Data($0.utf8) }
        guard projection.finished, header["Name"] == bucket, header["EncodingType"] == "url",
              header["Prefix"].flatMap(S3Listing.decodedKey)?.utf8.elementsEqual(prefix.utf8) == true,
              header["Delimiter"].flatMap(S3Listing.decodedKey) == "/",
              header["KeyMarker"] == nil || markerKey != nil,
              (after == nil ? markerKey?.isEmpty != false : markerKey == after?.keyBytes),
              (header["VersionIdMarker"] ?? "") == (after?.version ?? ""),
              projection.rows.count + projection.prefixes.count <= S3Listing.pageSize else { throw S3Failure.unexpectedReply }

        let prefixBytes = Data(prefix.utf8)
        func directKey(_ text: String?, canBeFolder: Bool) -> String? {
            guard let key = text.flatMap(S3Listing.decodedKey), key.utf8.starts(with: prefixBytes) else { return nil }
            let leaf = key.utf8.dropFirst(prefixBytes.count)
            let significant = canBeFolder && leaf.last == 47 ? leaf.dropLast() : leaf
            return significant.contains(47) ? nil : key
        }
        for prefix in projection.prefixes {
            guard let child = directKey(prefix, canBeFolder: true), child.utf8.count > prefixBytes.count + 1,
                  child.utf8.last == 47 else { throw S3Failure.unexpectedReply }
        }

        let entries = try projection.rows.map { wire -> Page.Entry in
            guard let key = directKey(wire.fields["Key"], canBeFolder: false), !key.isEmpty else {
                throw S3Failure.unexpectedReply
            }
            if let after {
                let bytes = Data(key.utf8)
                guard after.keyBytes.lexicographicallyPrecedes(bytes)
                    || (after.keyBytes == bytes && after.version != nil) else { throw S3Failure.unexpectedReply }
            }
            let entry = try S3VersionListing.entry(wire.fields, isDeleteMarker: wire.isDeleteMarker)
            return .init(key: key, version: entry)
        }

        let next: Cursor?
        switch header["IsTruncated"] {
        case "true":
            guard let key = directKey(header["NextKeyMarker"], canBeFolder: true), !key.isEmpty,
                  !entries.isEmpty || !projection.prefixes.isEmpty else { throw S3Failure.unexpectedReply }
            let version = header["NextVersionIdMarker"].flatMap { $0.isEmpty ? nil : $0 }
            guard version.map(S3VersionListing.validVersion) != false else { throw S3Failure.unexpectedReply }
            let bytes = Data(key.utf8)
            if let after {
                guard after.keyBytes.lexicographicallyPrecedes(bytes)
                    || (after.keyBytes == bytes && version != nil && version != after.version) else {
                    throw S3Failure.unexpectedReply
                }
            }
            next = .init(keyBytes: bytes, version: version)
        case "false":
            guard header["NextKeyMarker"] == nil, header["NextVersionIdMarker"] == nil else { throw S3Failure.unexpectedReply }
            next = nil
        default: throw S3Failure.unexpectedReply
        }
        return .init(entries: entries, next: next)
    }

    static func combine(_ pages: [Page], prefix: String) throws -> Self {
        guard !pages.isEmpty, pages.count <= maximumPages else { throw S3Failure.responseLimit }
        var incomplete = pages.last?.next != nil
        var groups: [Data: (key: String, entries: [S3VersionListing.Entry])] = [:]
        for page in pages {
            for entry in page.entries {
                groups[Data(entry.key.utf8), default: (entry.key, [])].entries.append(entry.version)
            }
        }
        var rows: [Row] = []
        for group in groups.values {
            let leaf = Data(group.key.utf8.dropFirst(prefix.utf8.count))
            if leaf.isEmpty { continue } // The prefix itself can be a directory marker.
            guard let name = DownloadTreeManifest.localName(leaf), !name.contains("\\") else {
                incomplete = true
                continue
            }
            guard let latest = group.entries.first, latest.isLatest,
                  !group.entries.dropFirst().contains(where: \.isLatest),
                  Set(group.entries.map(\.version)).count == group.entries.count else { throw S3Failure.unexpectedReply }
            guard latest.isDeleteMarker else { continue }
            guard latest.version != "null", let date = latest.date else { incomplete = true; continue }
            let available = group.entries.dropFirst().first { !$0.isDeleteMarker }
            rows.append(.init(key: group.key, name: name, deletion: latest, deletedAt: date, earlier: available))
        }
        rows.sort { $0.deletedAt == $1.deletedAt ? $0.key.utf8.lexicographicallyPrecedes($1.key.utf8) : $0.deletedAt > $1.deletedAt }
        return .init(rows: rows, isIncomplete: incomplete)
    }
}

private final class S3VersionListingParser: NSObject, XMLParserDelegate {
    private static let root = "ListVersionsResult"
    private static let keys = Set(["Name", "Prefix", "Delimiter", "EncodingType", "IsTruncated", "KeyMarker", "VersionIdMarker",
                                   "NextKeyMarker", "NextVersionIdMarker"])
    private static let fields = Set(["Key", "VersionId", "IsLatest", "LastModified", "Size", "ETag", "StorageClass"])
    private struct Node {
        let name: String
        var text = ""
        var hasChild = false
    }
    private var path: [Node] = []
    private var count = 0
    private var values: [String: String] = [:]
    private var commonPrefix: String?
    private(set) var header: [String: String] = [:]
    private(set) var rows: [(isDeleteMarker: Bool, fields: [String: String])] = []
    private(set) var prefixes: [String] = []
    private(set) var finished = false

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                attributes: [String: String]) {
        count += 1
        let local = namespaceURI == S3Listing.namespace ? name : ""
        guard !Task.isCancelled, !finished, count <= 3_000, path.count < 16,
              !path.isEmpty || local == Self.root else { parser.abortParsing(); return }
        if let previous = path.indices.last { path[previous].hasChild = true }
        path.append(.init(name: local))
    }

    func parser(_ parser: XMLParser, foundCharacters text: String) {
        guard let index = path.indices.last, !path[index].name.isEmpty else { return }
        guard path[index].text.utf8.count + text.utf8.count <= 8_192 else { parser.abortParsing(); return }
        path[index].text += text
    }

    func parser(_ parser: XMLParser, foundCDATA data: Data) {
        guard let text = String(data: data, encoding: .utf8) else { parser.abortParsing(); return }
        self.parser(parser, foundCharacters: text)
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        guard let node = path.popLast() else { parser.abortParsing(); return }
        switch path.map(\.name) {
        case [Self.root] where Self.keys.contains(node.name):
            guard !node.hasChild, header.updateValue(node.text, forKey: node.name) == nil else { parser.abortParsing(); return }
        case [Self.root, "Version"], [Self.root, "DeleteMarker"]:
            if Self.fields.contains(node.name), node.hasChild || values.updateValue(node.text, forKey: node.name) != nil {
                parser.abortParsing()
            }
        case [Self.root] where node.name == "Version" || node.name == "DeleteMarker":
            rows.append((node.name == "DeleteMarker", values))
            values.removeAll(keepingCapacity: true)
        case [Self.root, "CommonPrefixes"] where node.name == "Prefix":
            guard !node.hasChild, commonPrefix == nil else { parser.abortParsing(); return }
            commonPrefix = node.text
        case [Self.root] where node.name == "CommonPrefixes":
            guard let commonPrefix else { parser.abortParsing(); return }
            prefixes.append(commonPrefix)
            self.commonPrefix = nil
        case [] where node.name == Self.root: finished = true
        default: break
        }
    }
}
