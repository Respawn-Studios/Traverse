#if DEBUG
import Foundation
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import CloudStorage
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import LocalStorage
import Testing

@Suite struct BackblazeBucketLifecycleTests {
    enum Reply: CaseIterable, Equatable, Sendable {
        case rules, hideWithoutCompanion, unconfigured, denied, wrong404, duplicate404, wrongBucket404, oversized404
        case unexpectedOK, emptyOK, date, awsRetentionCount, tags, disabled, transition, oversizedOK, networkFailure

        var expected: BackblazeBucketLifecycle {
            switch self {
            case .rules: .configured(.init(reportedRules: 4, prefixFilteredRules: 3, hideCurrent: 1, deleteEarlier: 1,
                removeOrphanMarkers: 1, abortIncompleteUploads: 1))
            case .hideWithoutCompanion: .configured(.init(reportedRules: 1, prefixFilteredRules: 1, hideCurrent: 1,
                deleteEarlier: 0, removeOrphanMarkers: 0, abortIncompleteUploads: 0))
            case .unconfigured: .unconfigured
            default: .unavailable
            }
        }

        func response() throws -> (Int, Data, [String: String]) {
            func rule(_ action: String, prefix: String? = "Private Prefix/", enabled: Bool = true) -> String {
                let filter = prefix.map { "<Filter><Prefix>\($0)</Prefix></Filter>" } ?? ""
                return "<Rule><Status>\(enabled ? "Enabled" : "Disabled")</Status>\(filter)\(action)</Rule>"
            }
            func configuration(_ rules: String, namespaced: Bool = true) -> (Int, Data, [String: String]) {
                let namespace = namespaced ? " xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\"" : ""
                return (200, Data("<LifecycleConfiguration\(namespace)>\(rules)</LifecycleConfiguration>".utf8), [:])
            }
            let hide = rule("<Expiration><Days>30</Days></Expiration>")
            let absence = "<Code>NoSuchLifecycleConfiguration</Code>"
            switch self {
            case .rules:
                return configuration(hide + rule("<Expiration><ExpiredObjectDeleteMarker>true</ExpiredObjectDeleteMarker></Expiration>")
                    + rule("<NoncurrentVersionExpiration><NoncurrentDays>90</NoncurrentDays></NoncurrentVersionExpiration>")
                    + rule("<AbortIncompleteMultipartUpload><DaysAfterInitiation>7</DaysAfterInitiation></AbortIncompleteMultipartUpload>", prefix: ""))
            case .hideWithoutCompanion: return configuration(hide, namespaced: false)
            case .unconfigured, .denied, .wrong404, .duplicate404, .wrongBucket404, .oversized404:
                let fields: String = switch self {
                case .wrong404: "<Code>NoSuchBucket</Code>"
                case .duplicate404: absence + "<Code>AccessDenied</Code>"
                case .wrongBucket404: absence + "<BucketName>different-bucket</BucketName>"
                case .oversized404: absence + "<Message>" + String(repeating: "x", count: 8 << 10) + "</Message>"
                default: absence + "<Message>The lifecycle configuration does not exist.</Message>"
                }
                return (self == .denied ? 403 : 404, Data("<Error>\(fields)</Error>".utf8), [:])
            case .unexpectedOK: return (200, Data("<Error>\(absence)</Error>".utf8), [:])
            case .emptyOK: return configuration("")
            case .date: return configuration(rule("<Expiration><Date>2026-12-01T00:00:00Z</Date></Expiration>"))
            case .awsRetentionCount:
                return configuration(rule("<NoncurrentVersionExpiration><NoncurrentDays>90</NoncurrentDays>"
                    + "<NewerNoncurrentVersions>2</NewerNoncurrentVersions></NoncurrentVersionExpiration>"))
            case .tags:
                return configuration(hide.replacingOccurrences(of: "<Prefix>Private Prefix/</Prefix>",
                    with: "<Tag><Key>private</Key><Value>value</Value></Tag>"))
            case .disabled: return configuration(rule("<Expiration><Days>30</Days></Expiration>", enabled: false))
            case .transition: return configuration(rule("<Transition><Days>30</Days><StorageClass>GLACIER</StorageClass></Transition>"))
            case .oversizedOK: return (200, Data(repeating: 32, count: S3BucketLifecycle.maximumBytes + 1), [:])
            case .networkFailure: throw S3Failure.unavailable
            }
        }
    }

    @Test(arguments: Reply.allCases)
    func keepsReportedRulesExplicitlyUnconfiguredAndUnavailableDistinct(_ reply: Reply) async throws {
        let wire = Wire(reply: reply)
        let session = Self.session(wire)
        let page = try await session.connect(to: Self.target(), using: Self.key())
        #expect(page.canCheckBackblazeLifecycle && !page.canCheckBucketSettings && !page.canCheckScalewayVersioning && !page.canUpload)
        #expect(await wire.lifecycleReads == 0)
        #expect(try await session.backblazeBucketLifecycle(in: page) == reply.expected)
        #expect(await wire.lifecycleReads == 1)
        #expect(await wire.rejected == 0)
    }

    @Test func exactProviderAndRootAreRequiredAndOldPagesCannotRead() async throws {
        for (service, prefix) in [(S3ObjectStorageService.compatible, ""), (.backblaze, "Nested")] {
            let wire = Wire()
            let session = Self.session(wire)
            let page = try await session.connect(to: Self.target(service: service, prefix: prefix), using: Self.key())
            #expect(!page.canCheckBackblazeLifecycle)
            await #expect(throws: S3Failure.changed) { try await session.backblazeBucketLifecycle(in: page) }
            #expect(await wire.lifecycleReads == 0)
        }
        let wire = Wire()
        let session = Self.session(wire)
        let root = try await session.connect(to: Self.target(), using: Self.key())
        let current = try await session.list(root.folder)
        await #expect(throws: S3Failure.changed) { try await session.backblazeBucketLifecycle(in: root) }
        await #expect(throws: S3Failure.changed) { try await session.backblazeBucketLifecycle(in: current) { false } }
        let childFolder = try #require(current.items.first?.folder)
        let child = try await session.list(childFolder)
        #expect(!child.canCheckBackblazeLifecycle)
        await #expect(throws: S3Failure.changed) { try await session.backblazeBucketLifecycle(in: child) }
        #expect(await wire.lifecycleReads == 0)
    }

    @MainActor @Test func retiresTheCheckIfTheVisitChangesWhileReading() async throws {
        let visit = Visit()
        let wire = Wire(afterResponse: { visit.current = false })
        let session = Self.session(wire)
        let page = try await session.connect(to: Self.target(), using: Self.key())
        await #expect(throws: S3Failure.changed) { try await session.backblazeBucketLifecycle(in: page) { visit.current } }
        #expect(await wire.lifecycleReads == 1)
    }

    @Test func theAmazonParserStillAcceptsItsOwnLifecycleShape() throws {
        let (status, body, _) = try Reply.disabled.response()
        #expect(status == 200)
        let report = try S3BucketLifecycle.decode(body)
        #expect(report.disabledRules == 1 && report.enabledRules == 0)
    }

    @MainActor private final class Visit { var current = true }

    private static func session(_ wire: Wire) -> S3BucketSession {
        S3BucketSession(allowingServerChanges: false, generatedRequest: { try await wire.send($0, limit: $1) })
    }

    private static func key() throws -> S3AccessKey {
        try .init(id: "generated-key", secret: "generated-secret", sessionToken: "")
    }

    private static func target(service: S3ObjectStorageService = .backblaze, prefix: String = "") throws -> S3BucketTarget {
        try .init(endpoint: service == .compatible ? "https://s3.us-west-004.backblazeb2.com" : "",
                  bucket: "generated-bucket", prefix: prefix, region: "us-west-004", service: service)
    }

    private actor Wire {
        private let reply: Reply
        private let afterResponse: (@MainActor @Sendable () -> Void)?
        private(set) var lifecycleReads = 0
        private(set) var rejected = 0

        init(reply: Reply = .rules, afterResponse: (@MainActor @Sendable () -> Void)? = nil) {
            self.reply = reply
            self.afterResponse = afterResponse
        }

        func send(_ request: URLRequest, limit: Int) async throws -> (Int, Data, [String: String]) {
            guard let url = request.url, let address = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  address.scheme == "https", address.host == "s3.us-west-004.backblazeb2.com", address.percentEncodedPath == "/generated-bucket",
                  request.httpMethod == "GET", request.httpBody == nil,
                  request.value(forHTTPHeaderField: "Authorization")?.contains("Credential=generated-key/") == true,
                  request.value(forHTTPHeaderField: "x-amz-expected-bucket-owner") == nil
            else { rejected += 1; throw S3Failure.unexpectedReply }
            if address.percentEncodedQuery == "lifecycle=", limit == S3BucketLifecycle.maximumBytes {
                lifecycleReads += 1
                let response = try reply.response()
                await afterResponse?()
                return response
            }
            if let query = address.queryItems, query.contains(.init(name: "list-type", value: "2")),
               let prefix = query.first(where: { $0.name == "prefix" })?.value, ["", "Nested/"].contains(prefix) {
                let child = prefix.isEmpty ? "<CommonPrefixes><Prefix>Nested%2F</Prefix></CommonPrefixes>" : ""
                let encoded = prefix.isEmpty ? "" : "Nested%2F"
                return (200, Data("""
                    <ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">
                    <Name>generated-bucket</Name><Prefix>\(encoded)</Prefix><Delimiter>%2F</Delimiter>
                    <EncodingType>url</EncodingType><IsTruncated>false</IsTruncated>\(child)</ListBucketResult>
                    """.utf8), [:])
            }
            rejected += 1
            throw S3Failure.unexpectedReply
        }
    }
}
#endif
