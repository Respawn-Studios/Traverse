#if DEBUG
import Foundation
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import CloudStorage
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import LocalStorage
import Testing

@Suite struct S3AWSOriginalTextBucketEligibilityTests {
    @Test func awsOriginalSaveChecksTheSignedBucketBeforeReturningItsCanonicalOwner() async throws {
        let wire = Wire()
        let (session, page) = try await connected(wire, service: .amazon, owner: Wire.account)

        #expect(try await session.checkAWSOriginalTextBucketForVerification(in: page) == Wire.owner)
        #expect(await wire.probes == Probe.allCases)
        #expect(!page.canUpload)
    }

    @Test(arguments: Refusal.cases)
    func awsOriginalSaveRequiresExactBucketResponses(_ refusal: Refusal) async throws {
        let wire = Wire(refusal: refusal)
        let (session, page) = try await connected(wire, service: .amazon, owner: Wire.account)

        await #expect(throws: refusal.failure) {
            try await session.checkAWSOriginalTextBucketForVerification(in: page)
        }
        let last = try #require(Probe.allCases.firstIndex(of: refusal.operation))
        #expect(await wire.probes == Array(Probe.allCases.prefix(through: last)))
    }

    @Test(arguments: [false, true])
    func awsOriginalSaveRequiresNativeAWSAndExpectedOwner(usesAWS: Bool) async throws {
        let service: S3ObjectStorageService = usesAWS ? .amazon : .compatible
        let owner = usesAWS ? nil : Wire.account
        let wire = Wire(expectedAccount: owner)
        let (session, page) = try await connected(wire, service: service, owner: owner)

        await #expect(throws: S3AWSOriginalTextBucketFailure.unavailable) {
            try await session.checkAWSOriginalTextBucketForVerification(in: page)
        }
        #expect(await wire.probes.isEmpty)
    }

    private func connected(_ wire: Wire, service: S3ObjectStorageService, owner: String?) async throws
        -> (S3BucketSession, S3BucketPage) {
        let session = S3BucketSession(generatedRequest: { try await wire.send($0, limit: $1) })
        let target = try S3BucketTarget(endpoint: "https://" + Wire.awsHost, bucket: Wire.bucket,
            prefix: "Selected", region: "us-east-1", expectedBucketOwner: owner, service: service)
        let key = try S3AccessKey(id: "generated", secret: "generated-secret", sessionToken: "")
        let page = try await session.connect(to: target, using: key, permittingNewObjects: false)
        return (session, page)
    }

    enum Probe: String, CaseIterable, Sendable {
        case versioning, ownershipControls, objectLock = "object-lock", lifecycle, acl
        case publicAccessBlock, policy, replication, encryption

        var limit: Int {
            switch self {
            case .versioning: S3BucketVersioning.maximumBytes
            case .publicAccessBlock: S3BucketPublicAccess.maximumBytes
            case .encryption: S3BucketEncryption.maximumBytes
            default: S3EarlierTextPromotionEligibility.xmlLimit
            }
        }

        var failure: S3AWSOriginalTextBucketFailure {
            switch self {
            case .versioning: .versioning
            case .ownershipControls: .ownership
            case .objectLock: .objectLock
            case .lifecycle: .lifecycle
            case .acl: .acl
            case .publicAccessBlock: .publicAccess
            case .policy: .policy
            case .replication: .replication
            case .encryption: .encryption
            }
        }

        var validResponse: (Int, Data, [String: String]) {
            let status: Int
            let xml: String
            switch self {
            case .versioning:
                status = 200
                xml = XML.document("VersioningConfiguration", "<Status>Enabled</Status>")
            case .ownershipControls:
                status = 200
                xml = XML.document("OwnershipControls", "<Rule><ObjectOwnership>BucketOwnerEnforced</ObjectOwnership></Rule>")
            case .objectLock:
                status = 404
                xml = XML.errorDocument("ObjectLockConfigurationNotFoundError")
            case .lifecycle:
                status = 404
                xml = XML.errorDocument("NoSuchLifecycleConfiguration")
            case .acl:
                status = 200
                xml = Self.aclDocument()
            case .publicAccessBlock:
                status = 200
                xml = Self.blockDocument()
            case .policy:
                status = 404
                xml = XML.errorDocument("NoSuchBucketPolicy")
            case .replication:
                status = 404
                xml = XML.errorDocument("ReplicationConfigurationNotFoundError")
            case .encryption:
                status = 200
                xml = Self.encryptionDocument("AES256", extra: "<BlockedEncryptionTypes><EncryptionType>SSE-C</EncryptionType></BlockedEncryptionTypes>")
            }
            return (status, Data(xml.utf8), [:])
        }

        static func aclDocument(grantee: String = Wire.owner, extra: String = "") -> String {
            XML.document("AccessControlPolicy", "<Owner><ID>\(Wire.owner)</ID></Owner><AccessControlList>"
                + "<Grant><Grantee xmlns:xsi=\"http://www.w3.org/2001/XMLSchema-instance\" xsi:type=\"CanonicalUser\">"
                + "<ID>\(grantee)</ID></Grantee><Permission>FULL_CONTROL</Permission></Grant>\(extra)</AccessControlList>")
        }

        static let blockFields = ["BlockPublicAcls", "IgnorePublicAcls", "BlockPublicPolicy", "RestrictPublicBuckets"]

        static func blockDocument(disabled: String? = nil, missing: String? = nil) -> String {
            XML.document("PublicAccessBlockConfiguration", blockFields.filter { $0 != missing }.map {
                "<\($0)>\($0 == disabled ? "FALSE" : "TRUE")</\($0)>"
            }.joined())
        }

        static func encryptionDocument(_ algorithm: String, key: String = "", extra: String = "") -> String {
            XML.document("ServerSideEncryptionConfiguration", "<Rule><ApplyServerSideEncryptionByDefault>"
                + "<SSEAlgorithm>\(algorithm)</SSEAlgorithm>\(key)</ApplyServerSideEncryptionByDefault>\(extra)</Rule>")
        }
    }

    struct Refusal: Sendable, CustomStringConvertible {
        let description: String
        let operation: Probe
        let response: (Int, Data, [String: String])
        let failure: S3AWSOriginalTextBucketFailure

        init(_ description: String, _ operation: Probe, _ status: Int, _ body: String,
             headers: [String: String] = [:], failure: S3AWSOriginalTextBucketFailure? = nil) {
            self.description = description
            self.operation = operation
            response = (status, Data(body.utf8), headers)
            self.failure = failure ?? operation.failure
        }

        static let cases: [Self] = [
            .init("suspended versioning", .versioning, 200, XML.document("VersioningConfiguration", "<Status>Suspended</Status>")),
            .init("charged versioning", .versioning, 200, XML.document("VersioningConfiguration", "<Status>Enabled</Status>"),
                  headers: ["x-amz-request-charged": "requester"]),
            .init("preferred ownership", .ownershipControls, 200,
                  XML.document("OwnershipControls", "<Rule><ObjectOwnership>BucketOwnerPreferred</ObjectOwnership></Rule>")),
            .init("ambiguous lock", .objectLock, 404, XML.errorDocument("NoSuchBucket")),
            .init("lifecycle exists", .lifecycle, 200, "<LifecycleConfiguration/>"),
            .init("other ACL owner", .acl, 200, Probe.aclDocument(grantee: String(repeating: "b", count: 64))),
            .init("public ACL grant", .acl, 200, Probe.aclDocument(extra: "<Grant><Grantee>"
                  + "<URI>http://acs.amazonaws.com/groups/global/AllUsers</URI></Grantee><Permission>READ</Permission></Grant>")),
            .init("missing public block flag", .publicAccessBlock, 200, Probe.blockDocument(missing: "IgnorePublicAcls")),
            .init("public policy exists", .policy, 200, #"{"Statement":[{"Effect":"Allow","Principal":"*"}]}"#),
            .init("restricted policy exists", .policy, 200,
                  #"{"Statement":[{"Effect":"Allow","Principal":{"AWS":"arn:aws:iam::999999999999:root"}}]}"#),
            .init("opaque policy 404", .policy, 404, ""),
            .init("wrong policy code", .policy, 404, XML.errorDocument("NoSuchBucket")),
            .init("policy denial", .policy, 403, XML.errorDocument("NoSuchBucketPolicy")),
            .init("policy error in success", .policy, 200, XML.errorDocument("NoSuchBucketPolicy")),
            .init("different bucket in policy reply", .policy, 404, XML.errorDocument("NoSuchBucketPolicy", bucket: "different-bucket")),
            .init("duplicate policy code", .policy, 404, "<Error><Code>NoSuchBucketPolicy</Code><Code>NoSuchBucketPolicy</Code></Error>"),
            .init("truncated policy XML", .policy, 404, "<Error><Code>NoSuchBucketPolicy</Code>"),
            .init("oversized policy error", .policy, 404, String(repeating: " ", count: Probe.policy.limit + 1), failure: .unavailable),
            .init("replication configured", .replication, 200, "<ReplicationConfiguration><Rule><Status>Disabled</Status></Rule></ReplicationConfiguration>"),
            .init("opaque replication 404", .replication, 404, ""),
            .init("policy code used for replication", .replication, 404, XML.errorDocument("NoSuchBucketPolicy")),
            .init("charged replication", .replication, 404, XML.errorDocument("ReplicationConfigurationNotFoundError"),
                  headers: ["x-amz-request-charged": "requester"]),
            .init("encryption unreported", .encryption, 404, XML.errorDocument("ServerSideEncryptionConfigurationNotFoundError")),
            .init("no encryption algorithm", .encryption, 200, XML.document("ServerSideEncryptionConfiguration", "<Rule><BucketKeyEnabled>false</BucketKeyEnabled></Rule>")),
            .init("KMS", .encryption, 200, Probe.encryptionDocument("aws:kms")),
            .init("DSSE-KMS", .encryption, 200, Probe.encryptionDocument("aws:kms:dsse")),
            .init("SSE-C", .encryption, 200, Probe.encryptionDocument("SSE-C")),
            .init("AES256 plus a KMS key", .encryption, 200, Probe.encryptionDocument("AES256", key: "<KMSMasterKeyID>unexpected</KMSMasterKeyID>")),
            .init("AES256 plus bucket key", .encryption, 200, Probe.encryptionDocument("AES256", extra: "<BucketKeyEnabled>true</BucketKeyEnabled>"))
        ] + Probe.blockFields.map { field in
            .init("\(field) disabled", .publicAccessBlock, 200, Probe.blockDocument(disabled: field))
        }
    }

    private actor Wire {
        static let bucket = "generated-owned-bucket"
        static let account = "123456789012"
        static let owner = String(repeating: "a", count: 64)
        static let awsHost = "s3.us-east-1.amazonaws.com"

        let expectedAccount: String?
        let refusal: Refusal?
        private(set) var probes: [Probe] = []

        init(expectedAccount: String? = Wire.account, refusal: Refusal? = nil) {
            self.expectedAccount = expectedAccount
            self.refusal = refusal
        }

        func send(_ request: URLRequest, limit: Int) throws -> (Int, Data, [String: String]) {
            let url = try #require(request.url)
            let route = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
            try #require(request.httpMethod == "GET" && request.httpBody == nil)
            try #require(route.scheme == "https" && route.host == Self.awsHost && route.path == "/" + Self.bucket)
            try #require(request.value(forHTTPHeaderField: "x-amz-expected-bucket-owner") == expectedAccount)
            let authorization = try #require(request.value(forHTTPHeaderField: "Authorization"))
            try #require(authorization.hasPrefix("AWS4-HMAC-SHA256 "))
            try #require(authorization.contains("x-amz-expected-bucket-owner") == (expectedAccount != nil))
            let query = route.queryItems ?? []
            if query.contains(.init(name: "list-type", value: "2")) {
                try #require(query.contains(.init(name: "prefix", value: "Selected/")))
                let body = XML.document("ListBucketResult", "<Name>\(Self.bucket)</Name><Prefix>Selected%2F</Prefix>"
                    + "<EncodingType>url</EncodingType><Delimiter>%2F</Delimiter><IsTruncated>false</IsTruncated>")
                return (200, Data(body.utf8), [:])
            }
            try #require(query.count == 1)
            let probe = try #require(query.first.flatMap { Probe(rawValue: $0.name) })
            try #require(query.first?.value == "" && limit == probe.limit)
            probes.append(probe)
            if let refusal, probe == refusal.operation { return refusal.response }
            return probe.validResponse
        }
    }

    private enum XML {
        static func document(_ root: String, _ content: String) -> String {
            "<\(root) xmlns=\"\(S3Listing.namespace)\">\(content)</\(root)>"
        }

        static func errorDocument(_ code: String, bucket: String = Wire.bucket) -> String {
            "<Error><Code>\(code)</Code><BucketName>\(bucket)</BucketName></Error>"
        }
    }
}
#endif
