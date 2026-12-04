#if DEBUG
import Foundation
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import CloudStorage
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import LocalStorage
import Testing

@Suite struct WasabiBucketComplianceTests {
    enum Reply: CaseIterable, Sendable { case enabled, zeroDays, disabled, missing, denied, duplicate, malformed }

    @Test(arguments: Reply.allCases)
    func readsOnlyTheCurrentNamedWasabiBucket(_ reply: Reply) async throws {
        let wire = Wire(reply)
        let session = S3BucketSession(allowingServerChanges: false, generatedRequest: { try await wire.send($0, limit: $1) })
        let target = try Self.target(service: .wasabi, prefix: "")
        let page = try await session.connect(to: target, using: Self.key())
        #expect(page.canCheckWasabiCompliance && !page.canCheckBucketSettings && !page.canUpload)
        switch reply {
        case .enabled:
            let report = try await session.wasabiBucketCompliance(in: page)
            #expect(report.status == .enabled && report.isLocked == true && report.retentionDays == 365)
            #expect(report.conditionalHold == false && report.deletesAfterRetention == true)
            let timestamp = try Date.ISO8601FormatStyle().parse("2026-11-30T12:00:00Z")
            #expect(report.lockTime == .date(timestamp))
        case .zeroDays:
            let report = try await session.wasabiBucketCompliance(in: page)
            #expect(report.status == .enabled && report.retentionDays == 0)
            #expect(report.lockTime == .off && report.isLocked == false)
        case .disabled:
            let report = try await session.wasabiBucketCompliance(in: page)
            #expect(report.status == .disabled && report.isLocked == nil && report.lockTime == nil)
            #expect(report.retentionDays == nil && report.conditionalHold == nil && report.deletesAfterRetention == nil)
        case .missing:
            await #expect(throws: WasabiBucketComplianceFailure.notReported) {
                try await session.wasabiBucketCompliance(in: page)
            }
        case .denied:
            await #expect(throws: S3Failure.accessDenied) { try await session.wasabiBucketCompliance(in: page) }
        case .duplicate, .malformed:
            await #expect(throws: S3Failure.unexpectedReply) { try await session.wasabiBucketCompliance(in: page) }
        }
        #expect(await wire.policyReads == 1)
        _ = try await session.list(page.folder)
        await #expect(throws: S3Failure.changed) { try await session.wasabiBucketCompliance(in: page) }
        #expect(await wire.policyReads == 1)
    }

    @Test func genericSameHostAndPrefixedWasabiStayOutOfScope() async throws {
        let wire = Wire(.enabled)
        let session = S3BucketSession(generatedRequest: { try await wire.send($0, limit: $1) })
        let prefixed = try await session.connect(to: Self.target(service: .wasabi, prefix: "Only+This"), using: Self.key())
        #expect(!prefixed.canCheckWasabiCompliance && !prefixed.canUpload)
        await #expect(throws: WasabiBucketComplianceFailure.unavailable) { try await session.wasabiBucketCompliance(in: prefixed) }
        await session.disconnect()
        let generic = try await session.connect(to: Self.target(service: .compatible, prefix: ""), using: Self.key())
        #expect(!generic.canCheckWasabiCompliance && !generic.canUpload)
        await #expect(throws: WasabiBucketComplianceFailure.unavailable) { try await session.wasabiBucketCompliance(in: generic) }
        #expect(await wire.policyReads == 0)
    }

    private static func target(service: S3ObjectStorageService, prefix: String) throws -> S3BucketTarget {
        try .init(endpoint: "https://s3.eu-central-1.wasabisys.com", bucket: "generated-bucket",
            prefix: prefix, region: "eu-central-1", service: service)
    }

    private static func key() throws -> S3AccessKey {
        try .init(id: "generated-key", secret: "generated-secret", sessionToken: "")
    }

    private actor Wire {
        let reply: Reply
        private(set) var policyReads = 0

        init(_ reply: Reply) { self.reply = reply }

        func send(_ request: URLRequest, limit: Int) throws -> (Int, Data, [String: String]) {
            let route = try #require(request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) })
            let auth = try #require(request.value(forHTTPHeaderField: "Authorization"))
            try #require(route.scheme == "https" && route.host == "s3.eu-central-1.wasabisys.com"
                && route.percentEncodedPath == "/generated-bucket" && request.httpMethod == "GET" && request.httpBody == nil
                && auth.contains("Credential=generated-key/") && auth.contains("/eu-central-1/s3/aws4_request")
                && request.value(forHTTPHeaderField: "x-amz-expected-bucket-owner") == nil)
            let query = route.queryItems ?? []
            if query == [.init(name: "compliance", value: "")] {
                policyReads += 1
                try #require(limit == WasabiBucketCompliance.maximumBytes)
                switch reply {
                case .enabled:
                    return xml("""
                        <BucketComplianceConfiguration xmlns="http://s3.amazonaws.com/doc/2006-03-01/">
                        <Status>enabled</Status><LockTime>2026-11-30T12:00:00Z</LockTime><IsLocked>true</IsLocked>
                        <RetentionDays>365</RetentionDays><ConditionalHold>false</ConditionalHold><DeleteAfterRetention>true</DeleteAfterRetention>
                        </BucketComplianceConfiguration>
                        """)
                case .zeroDays:
                    return xml("""
                        <BucketComplianceConfiguration><Status>enabled</Status><RetentionDays>0</RetentionDays>
                        <LockTime>off</LockTime><IsLocked>false</IsLocked></BucketComplianceConfiguration>
                        """)
                case .disabled:
                    return xml("<BucketComplianceConfiguration><Status>disabled</Status></BucketComplianceConfiguration>")
                case .missing: return (404, Data(), [:])
                case .denied: return (403, Data(), [:])
                case .duplicate:
                    return xml("<BucketComplianceConfiguration><Status>enabled</Status><Status>disabled</Status></BucketComplianceConfiguration>")
                case .malformed:
                    return xml("<BucketComplianceConfiguration><Status>enabled</Status><RetentionDays>-1</RetentionDays></BucketComplianceConfiguration>")
                }
            }
            let prefix = try #require(query.first(where: { $0.name == "prefix" })?.value)
            try #require(prefix.isEmpty || prefix == "Only+This/")
            let encoded = prefix.isEmpty ? "" : "Only%2BThis%2F"
            return xml("""
                <ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Name>generated-bucket</Name>
                <Prefix>\(encoded)</Prefix><Delimiter>%2F</Delimiter><EncodingType>url</EncodingType>
                <IsTruncated>false</IsTruncated></ListBucketResult>
                """)
        }

        private func xml(_ text: String) -> (Int, Data, [String: String]) { (200, Data(text.utf8), [:]) }
    }
}
#endif
