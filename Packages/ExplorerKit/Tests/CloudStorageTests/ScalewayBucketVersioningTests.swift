#if DEBUG
import Foundation
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import CloudStorage
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import LocalStorage
import Testing

@Suite struct ScalewayBucketVersioningTests {
    private static let project = UUID(uuidString: "11111111-2222-4333-8444-555555555555")!
    private static let awsNamespace = "http://s3.amazonaws.com/doc/2006-03-01/"
    private static let scalewayNamespace = "http://s3.nl-ams.scw.cloud/generated-bucket/doc/2006-03-01/"

    enum Report: CaseIterable, Sendable {
        case regionalEnabled, standardSuspended, denied, missing, unsupported, malformed, missingStatus, foreignNamespace
        case wrongBucketNamespace, duplicateStatus, nestedStatus, unknownStatus, oversized

        var expected: ScalewayBucketVersioning {
            switch self {
            case .regionalEnabled: .enabled
            case .standardSuspended: .suspended
            default: .unreported
            }
        }

        var reply: (Int, Data, [String: String]) {
            func xml(_ fields: String, namespace: String = ScalewayBucketVersioningTests.awsNamespace) -> Data {
                Data("<VersioningConfiguration xmlns=\"\(namespace)\">\(fields)</VersioningConfiguration>".utf8)
            }
            let status = "<Status>Enabled</Status>"
            let bytes: Data = switch self {
            case .regionalEnabled: xml(status, namespace: ScalewayBucketVersioningTests.scalewayNamespace)
            case .standardSuspended: xml("<Status>Suspended</Status>")
            case .denied, .missing, .unsupported: xml(status)
            case .malformed: Data("<VersioningConfiguration".utf8)
            case .missingStatus: xml("")
            case .foreignNamespace: xml(status, namespace: "http://s3.fr-par.scw.cloud/generated-bucket/doc/2006-03-01/")
            case .wrongBucketNamespace: xml(status, namespace: "http://s3.nl-ams.scw.cloud/different-bucket/doc/2006-03-01/")
            case .duplicateStatus: xml(status + "<Status>Suspended</Status>")
            case .nestedStatus: xml("<Status><Value>Enabled</Value></Status>")
            case .unknownStatus: xml("<Status>FutureState</Status>")
            case .oversized: Data(repeating: 32, count: ScalewayBucketVersioning.maximumBytes + 1)
            }
            let code = switch self {
            case .denied: 403
            case .missing: 404
            case .unsupported: 501
            default: 200
            }
            return (code, bytes, [:])
        }
    }

    @Test(arguments: Report.allCases)
    func readsOneCheckedVersioningResponseOnlyOnRequest(_ report: Report) async throws {
        let wire = Wire(report: report)
        let session = Self.session(wire)
        let page = try await session.connectScaleway(to: Self.target(), using: Self.key(), projectID: Self.project)
        #expect(page.canCheckScalewayVersioning && !page.canCheckBucketSettings && !page.canUploadScalewayFile && !page.canUpload)
        #expect(await wire.versionChecks == 0)
        #expect(try await session.scalewayBucketVersioning(in: page) == report.expected)
        #expect(await wire.versionChecks == 1)
        #expect(await wire.projectLists == (report.expected == .unreported ? 2 : 3))
    }

    @Test func providerSpecificReadShapeLeavesTheCreationAdmissionUnchanged() async throws {
        let wire = Wire(report: .regionalEnabled)
        let session = Self.session(wire, permittingTestWrites: true)
        await #expect(throws: S3Failure.unexpectedReply) {
            try await session.connectScaleway(to: Self.target(), using: Self.key(), projectID: Self.project, permittingFileCreation: true)
        }
        #expect(await wire.versionChecks == 1)
    }

    @Test func refusesAnUnscopedConnectionAndAChosenPrefix() async throws {
        let rootWire = Wire(signed: false)
        let root = Self.session(rootWire)
        let unscoped = try await root.connect(to: Self.target(), using: Self.key())
        #expect(!unscoped.canCheckScalewayVersioning)
        await #expect(throws: S3Failure.bucketVersioningUnavailable) { try await root.scalewayBucketVersioning(in: unscoped) }
        #expect(await rootWire.versionChecks == 0)

        let genericWire = Wire(signed: false)
        let generic = Self.session(genericWire)
        let genericPage = try await generic.connect(to: Self.target(service: .compatible), using: Self.key())
        #expect(!genericPage.canCheckScalewayVersioning)
        await #expect(throws: S3Failure.bucketVersioningUnavailable) { try await generic.scalewayBucketVersioning(in: genericPage) }
        #expect(await genericWire.versionChecks == 0)

        let prefixWire = Wire(prefix: "Chosen/")
        let prefix = Self.session(prefixWire)
        let scopedPrefix = try await prefix.connectScaleway(to: Self.target(prefix: "Chosen"), using: Self.key(), projectID: Self.project)
        #expect(!scopedPrefix.canCheckScalewayVersioning)
        await #expect(throws: S3Failure.bucketVersioningUnavailable) {
            try await prefix.scalewayBucketVersioning(in: scopedPrefix)
        }
        #expect(await prefixWire.versionChecks == 0)
    }

    @Test func refusesAStalePageAndAStoppedVisitBeforeReading() async throws {
        let wire = Wire()
        let session = Self.session(wire)
        let page = try await session.connectScaleway(to: Self.target(), using: Self.key(), projectID: Self.project)
        let current = try await session.list(page.folder)
        await #expect(throws: S3Failure.changed) { try await session.scalewayBucketVersioning(in: page) }
        await #expect(throws: S3Failure.changed) { try await session.scalewayBucketVersioning(in: current) { false } }
        #expect(await wire.versionChecks == 0)
        #expect(await wire.projectLists == 1)
    }

    @Test(arguments: [2, 3])
    func cannotDiscloseAStatusWhenMembershipDisappears(_ losingMembershipOn: Int) async throws {
        let wire = Wire(losingMembershipOn: losingMembershipOn)
        let session = Self.session(wire)
        let page = try await session.connectScaleway(to: Self.target(), using: Self.key(), projectID: Self.project)
        #expect(try await session.scalewayBucketVersioning(in: page) == .unreported)
        #expect(await wire.projectLists == losingMembershipOn)
        #expect(await wire.versionChecks == losingMembershipOn - 2)
    }

    @MainActor @Test func retiresAResultWhenTheVisitChangesDuringTheVersionQuery() async throws {
        let visit = Visit()
        let wire = Wire(afterVersionReply: { await visit.end() })
        let session = Self.session(wire)
        let page = try await session.connectScaleway(to: Self.target(), using: Self.key(), projectID: Self.project)
        await #expect(throws: S3Failure.changed) { try await session.scalewayBucketVersioning(in: page) { visit.current } }
        #expect(await wire.projectLists == 2)
        #expect(await wire.versionChecks == 1)
    }

    @MainActor private final class Visit {
        private(set) var current = true
        func end() { current = false }
    }

    private static func session(_ wire: Wire, permittingTestWrites: Bool = false) -> S3BucketSession {
        S3BucketSession(allowingServerChanges: permittingTestWrites, allowingScalewaySingleFileCreation: permittingTestWrites,
            generatedRequest: { try await wire.send($0, limit: $1) })
    }

    private static func key() throws -> S3AccessKey {
        try S3AccessKey(id: "generated-key", secret: "generated-secret", sessionToken: "")
    }

    private static func target(prefix: String = "", service: S3ObjectStorageService = .scaleway) throws -> S3BucketTarget {
        try S3BucketTarget(endpoint: service == .compatible ? "https://s3.nl-ams.scw.cloud" : "",
            bucket: "generated-bucket", prefix: prefix, region: "nl-ams", service: service)
    }

    private actor Wire {
        let report: Report
        let signed: Bool
        let prefix: String
        let losingMembershipOn: Int?
        let afterVersionReply: (@Sendable () async -> Void)?
        private(set) var projectLists = 0
        private(set) var versionChecks = 0

        init(report: Report = .regionalEnabled, signed: Bool = true, prefix: String = "",
             losingMembershipOn: Int? = nil, afterVersionReply: (@Sendable () async -> Void)? = nil) {
            self.report = report
            self.signed = signed
            self.prefix = prefix
            self.losingMembershipOn = losingMembershipOn
            self.afterVersionReply = afterVersionReply
        }

        func send(_ request: URLRequest, limit: Int) async throws -> (Int, Data, [String: String]) {
            let route = try #require(request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) })
            let auth = try #require(request.value(forHTTPHeaderField: "Authorization"))
            let suffix = signed ? "@\(ScalewayBucketVersioningTests.project.uuidString.lowercased())" : ""
            try #require(route.host == "s3.nl-ams.scw.cloud" && route.scheme == "https")
            try #require(auth.contains("Credential=generated-key\(suffix)/") && auth.contains("/nl-ams/s3/aws4_request"))
            try #require(request.httpMethod == "GET" && request.httpBody == nil)
            #expect(request.value(forHTTPHeaderField: "If-Match") == nil && request.value(forHTTPHeaderField: "If-None-Match") == nil)
            let query = route.queryItems ?? []
            if route.percentEncodedPath == "/" {
                try #require(signed && query.isEmpty)
                projectLists += 1
                let name = projectLists == losingMembershipOn ? "different-bucket" : "generated-bucket"
                let listing = """
                <ListAllMyBucketsResult xmlns="\(ScalewayBucketVersioningTests.awsNamespace)">
                <Buckets><Bucket><Name>\(name)</Name><CreationDate>2026-11-01T00:00:00Z</CreationDate></Bucket></Buckets>
                </ListAllMyBucketsResult>
                """
                return (200, Data(listing.utf8), [:])
            }
            try #require(route.percentEncodedPath == "/generated-bucket")
            if query == [.init(name: "versioning", value: "")] {
                try #require(signed && prefix.isEmpty && limit == ScalewayBucketVersioning.maximumBytes)
                versionChecks += 1
                await afterVersionReply?()
                return report.reply
            }
            try #require(query.contains(.init(name: "list-type", value: "2"))
                && query.contains(.init(name: "prefix", value: prefix)))
            let listing = """
            <ListBucketResult xmlns="\(ScalewayBucketVersioningTests.awsNamespace)">
            <Name>generated-bucket</Name><Prefix>\(S3SignatureV4.encode(prefix))</Prefix><Delimiter>%2F</Delimiter><EncodingType>url</EncodingType>
            <IsTruncated>false</IsTruncated></ListBucketResult>
            """
            return (200, Data(listing.utf8), [:])
        }
    }
}
#endif
