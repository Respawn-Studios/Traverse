import Foundation
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import CloudStorage
import CryptoKit
import FileOperations
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import LocalStorage
import Testing

@Suite struct S3BucketTests {
    @Test func parsesAnExactS3BucketAndFolderAddress() throws {
        #expect(try S3BucketTarget.bucketAddress("fixture-bucket") == nil)
        let bareAddress = try S3BucketTarget.bucketAddress("s3://fixture.bucket/")
        let bare = try #require(bareAddress)
        #expect(bare.bucket == "fixture.bucket" && bare.prefix.isEmpty)
        let scopedAddress = try S3BucketTarget.bucketAddress("S3://fixture-bucket/Reports%20and%20Notes/100%25%2B/%F0%9F%A7%AD/\n")
        let location = try #require(scopedAddress)
        #expect(location.bucket == "fixture-bucket" && location.prefix.utf8.elementsEqual("Reports and Notes/100%+/🧭".utf8))
        let encodedAddress = try S3BucketTarget.bucketAddress("s3://fixture-bucket/A%252FB")
        let exactPercent = try #require(encodedAddress)
        #expect(exactPercent.prefix == "A%2FB")
        for invalid in [
            "s3://", "s3://user@fixture-bucket/", "s3://fixture-bucket:443/", "s3://fixture-bucket?x=y",
            "s3://fixture-bucket/A/B#title", "s3://fixture-bucket/A%2FB", "s3://fixture-bucket/%2E%2E/",
            "s3://fixture-bucket/A//B", "s3://fixture-bucket/A%5CB", "s3://fixture-bucket/A%FF",
            "s3://fixture-bucket/A%0A", "s3://fixture-bucket/A B", "s3://fixture-bucket/A%ZZ",
            "s3://fixture-bucket/" + String(repeating: "a", count: 1_024)
        ] {
            #expect(throws: S3Failure.invalidBucketAddress) { try S3BucketTarget.bucketAddress(invalid) }
        }
    }

    @Test func namedServicesBindTheSigningRegionAndOrigin() throws {
        func target(_ service: S3ObjectStorageService, _ address: String = "", region: String,
                    owner: String? = nil) throws -> S3BucketTarget {
            try .init(endpoint: address, bucket: "fixture-bucket", prefix: "Archive", region: region,
                expectedBucketOwner: owner, service: service)
        }
        let account = "0123456789abcdef0123456789abcdef"
        let r2 = try target(.cloudflare, "https://\(account).eu.r2.cloudflarestorage.com", region: "wrong-region")
        #expect(r2.region == "auto" && r2.service == .cloudflare && r2.expectedBucketOwner == nil)
        #expect(try r2.url(objectKey: "Archive/A.txt", query: []).url.absoluteString
            == "https://\(account).eu.r2.cloudflarestorage.com/fixture-bucket/Archive/A.txt")
        for suffix in ["r2.cloudflarestorage.com:8443", "r2.cloudflarestorage.com.example.test", "r2.cloudflarestorage.com/foreign"] {
            #expect(throws: S3Failure.invalidR2Endpoint) { try target(.cloudflare, "https://\(account).\(suffix)", region: "auto") }
        }
        #expect(throws: S3Failure.invalidR2Endpoint) { try target(.cloudflare, "https://wrong.r2.cloudflarestorage.com", region: "auto") }
        let b2 = try target(.backblaze, "https://ignored.example.test", region: "us-west-004")
        #expect(b2.serverName == "s3.us-west-004.backblazeb2.com" && b2.region == "us-west-004")
        #expect(throws: S3Failure.invalidRegion) { try target(.backblaze, region: "us-west-004.example.test") }
        #expect(try target(.wasabi, region: "us-east-1").serverName == "s3.wasabisys.com")
        #expect(try target(.wasabi, region: "ap-southeast-2").serverName == "s3.ap-southeast-2.wasabisys.com")
        #expect(throws: S3Failure.unsupportedUploadEndpoint) { try target(.backblaze, region: "us-west-004", owner: "123456789012") }
        let spaces = try target(.digitalOcean, "https://ignored.example.test", region: " blr1 ")
        #expect(spaces.serverName == "blr1.digitaloceanspaces.com" && spaces.region == "blr1")
        #expect(throws: S3Failure.invalidRegion) { try target(.digitalOcean, region: "wrong") }
        #expect(throws: S3Failure.unsupportedUploadEndpoint) { try target(.digitalOcean, region: "blr1", owner: "123456789012") }
        let aws = try target(.amazon, "https://ignored.example.test", region: "eu-west-2", owner: "123456789012")
        #expect(aws.serverName == "s3.eu-west-2.amazonaws.com" && aws.expectedBucketOwner == "123456789012")
        let hetzner = try target(.hetzner, "https://ignored.example.test", region: "hel1")
        #expect(try hetzner.url(objectKey: "Archive/A+B.txt", query: []).url.absoluteString
            == "https://fixture-bucket.hel1.your-objectstorage.com/Archive/A%2BB.txt")
        #expect(throws: S3Failure.invalidRegion) { try target(.hetzner, region: "fra1") }
        #expect(throws: S3Failure.invalidBucket) {
            try S3BucketTarget(endpoint: "", bucket: "generated.bucket", prefix: "", region: "fsn1", service: .hetzner)
        }
        let scaleway = try target(.scaleway, region: "it-mil")
        #expect(try scaleway.url(objectKey: "Archive/A+B.txt", query: []).url.absoluteString
            == "https://s3.it-mil.scw.cloud/fixture-bucket/Archive/A%2BB.txt")
        #expect(throws: S3Failure.unsupportedUploadEndpoint) { try target(.scaleway, region: "it-mil", owner: "123456789012") }
    }

    // These scripted requests use the injected Debug transport.
    #if DEBUG
    @Test func findsAmazonBucketsThroughOneRegionalReadWithoutOpeningABucket() async throws {
        let session = S3BucketSession(allowingServerChanges: false, generatedRequest: { request, limit in
            #expect(request.httpMethod == "GET")
            #expect(request.url?.absoluteString == "https://s3.eu-west-2.amazonaws.com/?bucket-region=eu-west-2&max-buckets=100")
            #expect(request.value(forHTTPHeaderField: "Authorization")?.contains("/eu-west-2/s3/aws4_request") == true)
            #expect(request.value(forHTTPHeaderField: "x-amz-security-token") == "generated-session-token")
            #expect(request.httpBody == nil && limit == 64 << 10)
            #expect(request.value(forHTTPHeaderField: "x-amz-expected-bucket-owner") == nil)
            return (200, Self.bucketCatalog("""
                <Bucket><Name>second-bucket</Name><BucketRegion>eu-west-2</BucketRegion></Bucket>
                <Bucket><Name>generated-bucket</Name></Bucket><Bucket><Name>LegacyBucket</Name></Bucket>
                """, continuation: "<ContinuationToken>opaque-provider-token</ContinuationToken>"), [:])
        })
        let key = try S3AccessKey(id: "generated-key", secret: "generated-secret", sessionToken: "generated-session-token")
        let result = try await session.discoverAmazonBuckets(region: " eu-west-2 ", using: key)
        #expect(result.names == ["generated-bucket", "second-bucket"] && result.isPartial)
        await #expect(throws: S3Failure.invalidRegion) {
            try await session.discoverAmazonBuckets(region: "eu-west-2.example.test", using: key)
        }
        let denied = S3BucketSession(generatedRequest: { _, _ in (403, Data(), [:]) })
        await #expect(throws: S3Failure.accessDenied) {
            try await denied.discoverAmazonBuckets(region: "eu-west-2", using: key)
        }
    }
    #endif

    @Test func refusesMismatchedOrUnboundedAmazonBucketCatalogs() throws {
        let empty = try S3BucketCatalog.decode(Self.bucketCatalog(""), in: "eu-west-2")
        #expect(empty.names.isEmpty && !empty.isPartial)
        let member = "<Bucket><Name>generated-bucket</Name></Bucket>"
        for rows in [member + member,
                     "<Bucket><Name>foreign-bucket</Name><BucketRegion>us-east-1</BucketRegion></Bucket>",
                     "<Bucket><Name><Part>generated-bucket</Part></Name></Bucket>",
                     (0...100).map { "<Bucket><Name>generated-\($0)</Name></Bucket>" }.joined()] {
            #expect(throws: S3Failure.unexpectedReply) { try S3BucketCatalog.decode(Self.bucketCatalog(rows), in: "eu-west-2") }
        }
        #expect(throws: S3Failure.responseLimit) { try S3BucketCatalog.decode(Data(count: 65_537), in: "eu-west-2") }
    }

    @Test func decodesOnlyCheckedAmazonBucketVersioningSettings() throws {
        func response(_ body: String) -> Data {
            Data("<VersioningConfiguration xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\">\(body)</VersioningConfiguration>".utf8)
        }
        #expect(try S3BucketVersioning.decode(response("")) == .init(state: .neverEnabled, mfaDelete: nil))
        #expect(try S3BucketVersioning.decode(response("<Status>Enabled</Status><MfaDelete>Enabled</MfaDelete>"))
            == .init(state: .enabled, mfaDelete: .enabled))
        #expect(try S3BucketVersioning.decode(response("<Status>Suspended</Status><MFADelete>Disabled</MFADelete>"))
            == .init(state: .suspended, mfaDelete: .disabled))
        for body in ["<Status>Unknown</Status>", "<Status><Value>Enabled</Value></Status>",
                     "<Status>Enabled</Status><Status>Enabled</Status>", "<Status xmlns=\"\">Enabled</Status>",
                     "<MFADelete>Enabled</MFADelete><MfaDelete>Disabled</MfaDelete>", "<Unexpected/>", "<![CDATA[Enabled]]>"] {
            #expect(throws: S3Failure.unexpectedReply) { try S3BucketVersioning.decode(response(body)) }
        }
        #expect(throws: S3Failure.unexpectedReply) { try S3BucketVersioning.decode(Data("<VersioningConfiguration/>".utf8)) }
        #expect(throws: S3Failure.responseLimit) { try S3BucketVersioning.decode(Data(count: 4_097)) }
    }

    @Test func decodesOnlyCheckedBucketObjectLockDefaults() throws {
        func decode(_ rules: String, namespace: String = S3Listing.namespace, enabled: String = "Enabled") throws -> S3BucketObjectLock {
            let opening = namespace.isEmpty ? "<ObjectLockConfiguration>" : #"<ObjectLockConfiguration xmlns="\#(namespace)">"#
            return try S3BucketObjectLock.decode(Data((opening + "<ObjectLockEnabled>" + enabled + "</ObjectLockEnabled>"
                + rules + "</ObjectLockConfiguration>").utf8))
        }
        let defaults = "<Rule><DefaultRetention><Mode>COMPLIANCE</Mode><Years>7</Years>"
            + "<DefaultEventHold><Days>20</Days></DefaultEventHold></DefaultRetention></Rule>"
        let report = try decode(defaults)
        #expect(report.defaultRetention?.mode == .compliance && report.defaultRetention?.period == .years(7))
        #expect(report.defaultEventHold == .days(20))
        let noDefault = try decode("", namespace: "")
        #expect(noDefault.defaultRetention == nil && noDefault.defaultEventHold == nil)
        for invalid in [defaults.replacingOccurrences(of: "<Years>7</Years>", with: "<Years>7</Years><Days>1</Days>"),
                        defaults.replacingOccurrences(of: "<Mode>COMPLIANCE</Mode>", with: ""),
                        defaults.replacingOccurrences(of: "<Days>20</Days>", with: "<Years>101</Years>"), defaults + defaults] {
            #expect(throws: S3Failure.unexpectedReply) { try decode(invalid) }
        }
        #expect(throws: S3Failure.unexpectedReply) { try decode(defaults, namespace: "https://unrelated.example.test") }
        #expect(throws: S3Failure.unexpectedReply) { try decode(defaults, enabled: "Unknown") }
    }

    @Test func decodesOnlyCompleteCheckedBucketPublicAccessSettings() throws {
        let acl = "<BlockPublicAcls>TRUE</BlockPublicAcls>"
        let remaining = """
            <IgnorePublicAcls>false</IgnorePublicAcls><BlockPublicPolicy>true</BlockPublicPolicy>
            <RestrictPublicBuckets>FALSE</RestrictPublicBuckets>
            """
        func response(_ body: String, attributes: String = "") -> Data {
            Data("<PublicAccessBlockConfiguration\(attributes)>\(body)</PublicAccessBlockConfiguration>".utf8)
        }
        let expected = S3BucketPublicAccess(blocksNewPublicACLs: true, ignoresPublicACLs: false,
            blocksNewPublicPolicies: true, restrictsPublicBuckets: false)
        #expect(try S3BucketPublicAccess.decode(response(acl + remaining)) == expected)
        #expect(try S3BucketPublicAccess.decode(response(acl + remaining, attributes: #" xmlns="http://s3.amazonaws.com/doc/2006-03-01/""#)) == expected)
        for data in [response(remaining), response(acl + remaining + acl), response(acl + remaining + "<Unexpected/>"),
                     response(acl.replacingOccurrences(of: "TRUE", with: "<Other/>") + remaining),
                     response(acl + remaining, attributes: #" xmlns="https://other.example.test/""#)] {
            #expect(throws: S3Failure.unexpectedReply) { try S3BucketPublicAccess.decode(data) }
        }
        #expect(throws: S3Failure.responseLimit) { try S3BucketPublicAccess.decode(Data(count: 4_097)) }
    }

    @Test func readsOnlyReportedAmazonDefaultEncryptionFields() throws {
        func document(_ rules: String) -> Data {
            Data("<ServerSideEncryptionConfiguration xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\">\(rules)</ServerSideEncryptionConfiguration>".utf8)
        }
        let defaultKMS = "<ApplyServerSideEncryptionByDefault><SSEAlgorithm>aws:kms</SSEAlgorithm><KMSKeyID>generated-key-alias</KMSKeyID></ApplyServerSideEncryptionByDefault>"
        let rule = "<Rule>\(defaultKMS)<BucketKeyEnabled>true</BucketKeyEnabled><BlockedEncryptionTypes><EncryptionType>SSE-C</EncryptionType></BlockedEncryptionTypes></Rule>"
        #expect(try S3BucketEncryption.decode(document(rule)) == .init(algorithm: .kms, bucketKeyEnabled: true, blocksCustomerProvidedKeys: true))
        let none = "<Rule><BlockedEncryptionTypes><EncryptionType>NONE</EncryptionType></BlockedEncryptionTypes></Rule>"
        #expect(try S3BucketEncryption.decode(document(none)) == .init(algorithm: nil, bucketKeyEnabled: nil, blocksCustomerProvidedKeys: false))
        let aes = "<Rule><ApplyServerSideEncryptionByDefault><SSEAlgorithm>AES256</SSEAlgorithm></ApplyServerSideEncryptionByDefault></Rule>"
        #expect(try S3BucketEncryption.decode(document(aes)) == .init(algorithm: .s3Managed, bucketKeyEnabled: nil, blocksCustomerProvidedKeys: nil))
        for malformed in ["", rule + rule, "<Rule><BucketKeyEnabled>unknown</BucketKeyEnabled></Rule>",
            "<Rule><SSEAlgorithm>AES256</SSEAlgorithm></Rule>", "<Rule xmlns=\"\">"+defaultKMS+"</Rule>",
            "<Rule><BlockedEncryptionTypes><EncryptionType>SSE-C</EncryptionType><EncryptionType>NONE</EncryptionType></BlockedEncryptionTypes></Rule>"] {
            #expect(throws: S3Failure.unexpectedReply) { try S3BucketEncryption.decode(document(malformed)) }
        }
        #expect(throws: S3Failure.responseLimit) { try S3BucketEncryption.decode(Data(count: 4_097)) }
    }

    @Test func summarizesBoundedAmazonLifecycleRulesWithoutDisplayingRuleValues() throws {
        func document(_ rules: String) -> Data {
            Data("<LifecycleConfiguration xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\">\(rules)</LifecycleConfiguration>".utf8)
        }
        let action = "<Expiration><Days>45</Days></Expiration>"
        let named = """
            <Rule><ID>Generated private label</ID><Filter><And><Prefix>Example/</Prefix>
            <Tag><Key>Project</Key><Value>Generated secret label</Value></Tag><ObjectSizeGreaterThan>127</ObjectSizeGreaterThan>
            </And></Filter><Status>Enabled</Status>\(action)
            <Transition><Days>0</Days><StorageClass>GLACIER</StorageClass></Transition>
            <Transition><Date>2030-01-01T00:00:00.000Z</Date><StorageClass>DEEP_ARCHIVE</StorageClass></Transition></Rule>
            """
        let unfiltered = """
            <Rule><Filter/><Status>Enabled</Status>
            <Expiration><ExpiredObjectDeleteMarker>true</ExpiredObjectDeleteMarker></Expiration>
            <NoncurrentVersionExpiration><NoncurrentDays>41</NoncurrentDays><NewerNoncurrentVersions>2</NewerNoncurrentVersions></NoncurrentVersionExpiration>
            <NoncurrentVersionTransition><NoncurrentDays>3</NoncurrentDays><StorageClass>GLACIER</StorageClass></NoncurrentVersionTransition>
            <AbortIncompleteMultipartUpload><DaysAfterInitiation>9</DaysAfterInitiation></AbortIncompleteMultipartUpload></Rule>
            """
        let disabled = "<Rule><Prefix>Other/</Prefix><Status>Disabled</Status>\(action)</Rule>"
        let result = try S3BucketLifecycle.decode(document(named + unfiltered + disabled))
        #expect(result.enabledRules == 2 && result.disabledRules == 1 && result.filteredRules == 1)
        #expect(S3BucketLifecycle.Action.allCases.allSatisfy { result.enabledRules(with: $0) == 1 })
        #expect(!String(reflecting: result).contains("Generated private label")
            && !String(reflecting: result).contains("Generated secret label"))
        for body in [
            "<Rule><Status>Enabled</Status></Rule>",
            "<Rule><Status>Unknown</Status>\(action)</Rule>",
            "<Rule><Status>Enabled</Status><Filter/><Prefix>Both</Prefix>\(action)</Rule>",
            "<Rule><Status>Enabled</Status><Filter><Tag><Key>Only</Key></Tag></Filter>\(action)</Rule>",
            "<Rule><Status xmlns=\"\">Enabled</Status>\(action)</Rule>",
            "<Rule><Status>Enabled</Status><Expiration><Days>0</Days></Expiration></Rule>",
            "<Rule><Status>Enabled</Status><Expiration><Days>4</Days><Days>8</Days></Expiration></Rule>",
            "<Rule><Status>Enabled</Status><Filter><ObjectSizeLessThan>unknown</ObjectSizeLessThan></Filter>\(action)</Rule>",
            String(repeating: disabled, count: 1_001)
        ] {
            #expect(throws: S3Failure.unexpectedReply) { try S3BucketLifecycle.decode(document(body)) }
        }
        #expect(throws: S3Failure.responseLimit) {
            try S3BucketLifecycle.decode(Data(count: S3BucketLifecycle.maximumBytes + 1))
        }
    }

    #if DEBUG
    @Test(arguments: [200, 403, 404]) func checksAmazonBucketSettingsFromItsConnectedRoot(status: Int) async throws {
        let session = S3BucketSession(generatedRequest: { request, limit in
            let url = try #require(request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) })
            let query = try #require(url.queryItems)
            #expect(url.host == "s3.eu-west-2.amazonaws.com" && url.path == "/generated-bucket")
            #expect(request.httpMethod == "GET" && request.httpBody == nil)
            #expect(request.value(forHTTPHeaderField: "x-amz-expected-bucket-owner") == "123456789012")
            if query.contains(.init(name: "list-type", value: "2")) {
                let folder = "<CommonPrefixes><Prefix>Archive%2F</Prefix></CommonPrefixes>"
                return (200, Data(Self.xml(prefix: "", elements: folder, continuation: nil).utf8), [:])
            }
            if query == [.init(name: "lifecycle", value: "")] {
                #expect(limit == S3BucketLifecycle.maximumBytes)
                let response = """
                    <LifecycleConfiguration><Rule><Filter/><Status>Enabled</Status>
                    <Expiration><Days>90</Days></Expiration></Rule></LifecycleConfiguration>
                    """
                return (status, status == 200 ? Data(response.utf8) : Data(), [:])
            }
            #expect(limit == 4_096)
            if query == [.init(name: "publicAccessBlock", value: "")] {
                let response = """
                    <PublicAccessBlockConfiguration><BlockPublicAcls>TRUE</BlockPublicAcls>
                    <IgnorePublicAcls>FALSE</IgnorePublicAcls><BlockPublicPolicy>TRUE</BlockPublicPolicy>
                    <RestrictPublicBuckets>FALSE</RestrictPublicBuckets></PublicAccessBlockConfiguration>
                    """
                return (status, status == 200 ? Data(response.utf8) : Data(), [:])
            }
            if query == [.init(name: "encryption", value: "")] {
                let response = """
                    <ServerSideEncryptionConfiguration xmlns="http://s3.amazonaws.com/doc/2006-03-01/">
                    <Rule><ApplyServerSideEncryptionByDefault><SSEAlgorithm>aws:kms:dsse</SSEAlgorithm>
                    </ApplyServerSideEncryptionByDefault><BucketKeyEnabled>false</BucketKeyEnabled></Rule>
                    </ServerSideEncryptionConfiguration>
                    """
                return (status, status == 200 ? Data(response.utf8) : Data(), [:])
            }
            #expect(query == [.init(name: "versioning", value: "")])
            let response = "<VersioningConfiguration xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\"><Status>Enabled</Status></VersioningConfiguration>"
            return (status, status == 200 ? Data(response.utf8) : Data(), [:])
        })
        let key = try S3AccessKey(id: "generated-key", secret: "generated-secret", sessionToken: "")
        let target = try S3BucketTarget(endpoint: "", bucket: "generated-bucket", prefix: "", region: "eu-west-2",
                                        expectedBucketOwner: "123456789012", service: .amazon)
        let root = try await session.connect(to: target, using: key)
        #expect(root.canCheckBucketSettings)
        if status == 200 {
            #expect(try await session.bucketVersioning(in: root) == .init(state: .enabled, mfaDelete: nil))
            let access = try await session.bucketPublicAccess(in: root)
            #expect(access.blocksNewPublicACLs && access.blocksNewPublicPolicies && !access.ignoresPublicACLs && !access.restrictsPublicBuckets)
            #expect(try await session.bucketEncryption(in: root) == .init(algorithm: .dualLayerKMS,
                bucketKeyEnabled: false, blocksCustomerProvidedKeys: nil))
            let lifecycle = try await session.bucketLifecycle(in: root)
            #expect(lifecycle.enabledRules == 1 && lifecycle.enabledRules(with: .expireCurrent) == 1)
        } else {
            let versioning: S3Failure = status == 403 ? .accessDenied : .bucketUnavailable
            let access: S3Failure = status == 403 ? .accessDenied : .bucketPublicAccessNotReported
            let encryption: S3Failure = status == 403 ? .accessDenied : .bucketEncryptionNotReported
            let lifecycle: S3Failure = status == 403 ? .accessDenied : .bucketLifecycleNotReported
            await #expect(throws: versioning) { try await session.bucketVersioning(in: root) }
            await #expect(throws: access) { try await session.bucketPublicAccess(in: root) }
            await #expect(throws: encryption) { try await session.bucketEncryption(in: root) }
            await #expect(throws: lifecycle) { try await session.bucketLifecycle(in: root) }
        }
        await session.disconnect()
        await #expect(throws: S3Failure.changed) { try await session.bucketVersioning(in: root) }
        await #expect(throws: S3Failure.changed) { try await session.bucketPublicAccess(in: root) }
        await #expect(throws: S3Failure.changed) { try await session.bucketEncryption(in: root) }
        await #expect(throws: S3Failure.changed) { try await session.bucketLifecycle(in: root) }
    }

    @Test func refusesBucketSettingsForAnAmazonPrefixOrAnotherProvider() async throws {
        for (service, prefix) in [(S3ObjectStorageService.amazon, "Archive"), (.compatible, "")] {
            let session = S3BucketSession(allowingServerChanges: false, generatedRequest: { request, _ in
                let query = try #require(request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems })
                try #require(query.contains(.init(name: "list-type", value: "2")))
                let encoded = prefix.isEmpty ? "" : "Archive%2F"
                return (200, Data(Self.xml(prefix: encoded, elements: "", continuation: nil).utf8), [:])
            })
            let target = try S3BucketTarget(endpoint: "https://generated.example.test", bucket: "generated-bucket",
                                            prefix: prefix, region: "eu-west-2", service: service)
            let key = try S3AccessKey(id: "generated-key", secret: "generated-secret", sessionToken: "")
            let page = try await session.connect(to: target, using: key)
            #expect(!page.canCheckBucketSettings)
            await #expect(throws: S3Failure.bucketVersioningUnavailable) { try await session.bucketVersioning(in: page) }
            await #expect(throws: S3Failure.bucketPublicAccessUnavailable) { try await session.bucketPublicAccess(in: page) }
            await #expect(throws: S3Failure.bucketEncryptionUnavailable) { try await session.bucketEncryption(in: page) }
            await #expect(throws: S3Failure.bucketLifecycleUnavailable) { try await session.bucketLifecycle(in: page) }
        }
    }
    #endif

    @Test func decodesOnlyBoundedAmazonObjectTagSets() throws {
        func document(_ content: String) -> Data {
            Data("<Tagging xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\">\(content)</Tagging>".utf8)
        }
        let tag = "<Tag><Key>Project</Key><Value>Alpha &amp; Beta 🧭</Value></Tag>"
        let parsed = try S3ObjectTags.decode(document("<TagSet>\(tag)<Tag><Key>project</Key><Value/></Tag></TagSet>"))
        #expect(parsed.tags.map(\.key) == ["Project", "project"])
        #expect(parsed.tags.map(\.value) == ["Alpha & Beta 🧭", ""])
        #expect(try S3ObjectTags.decode(document("<TagSet/>")).tags.isEmpty)
        for value in [
            "\(tag)\(tag)", "<Tag><Key>name</Key></Tag>", "<Tag><Key></Key><Value>value</Value></Tag>",
            "<Tag><Key>key</Key><Value><![CDATA[other]]></Value></Tag>",
            "<Tag><Key xmlns=\"\">key</Key><Value>value</Value></Tag>",
            "<Tag><Key>key</Key><Value>\(String(repeating: "🧭", count: 129))</Value></Tag>",
            "<Tag><Key>key</Key><Value>line&#10;break</Value></Tag>",
            (0..<11).map { "<Tag><Key>k\($0)</Key><Value/></Tag>" }.joined()
        ] {
            #expect(throws: S3Failure.unexpectedReply) { try S3ObjectTags.decode(document("<TagSet>\(value)</TagSet>")) }
        }
        #expect(throws: S3Failure.unexpectedReply) { try S3ObjectTags.decode(document("<TagSet/><TagSet/>")) }
        #expect(throws: S3Failure.responseLimit) { try S3ObjectTags.decode(Data(count: (32 << 10) + 1)) }
    }

    #if DEBUG
    enum ObjectTagCase: CaseIterable, Sendable { case current, unnumbered, changed, wrongReplyVersion, denied }

    @Test(arguments: ObjectTagCase.allCases)
    func readsOnlyTagsOfAnExactCurrentAmazonObjectVersion(_ mode: ObjectTagCase) async throws {
        let fixture = ObjectTagFixture(mode)
        let session = S3BucketSession(allowingServerChanges: false, generatedRequest: { request, maximum in
            try await fixture.send(request, maximum: maximum)
        })
        let access = try S3AccessKey(id: "generated-key", secret: "generated-secret", sessionToken: "")
        let target = try S3BucketTarget(endpoint: "", bucket: "generated-bucket", prefix: "", region: "eu-west-2", service: .amazon)
        let page = try await session.connect(to: target, using: access)
        let item = try #require(page.items.first)
        #expect(page.canReadObjectTags(item))
        switch mode {
        case .current:
            let result = try await session.objectTags(for: item, in: page)
            #expect(result.tags.map(\.value) == ["Fixture"])
        default:
            let failure: S3Failure = switch mode {
            case .unnumbered: .objectTagsRequireVersion
            case .denied: .accessDenied
            default: .changed
            }
            await #expect(throws: failure) { try await session.objectTags(for: item, in: page) }
        }
        let expected = switch mode {
        case .current, .changed: ["list", "head", "tags", "head"]
        case .denied, .wrongReplyVersion: ["list", "head", "tags"]
        case .unnumbered: ["list", "head"]
        }
        #expect(await fixture.reads == expected)
        await session.disconnect()
        await #expect(throws: S3Failure.changed) { try await session.objectTags(for: item, in: page) }
        #expect(await fixture.reads == expected)
    }

    private enum ObjectLockCase: Sendable, CaseIterable { case reported, omitted, malformed, unnumbered }

    @Test(arguments: ObjectLockCase.allCases)
    private func checksObjectLockWithOnlyTheNumberedObjectHEAD(_ mode: ObjectLockCase) async throws {
        let headers: [String: String] = switch mode {
        case .reported: ["x-amz-object-lock-mode": "COMPLIANCE", "x-amz-object-lock-retain-until-date": "2030-07-05T10:00:00.123Z",
                         "x-amz-object-lock-legal-hold": "OFF", "x-amz-object-lock-event-hold": "ON",
                         "x-amz-object-lock-event-hold-duration-days": "25",
                         "x-amz-expiration": #"expiry-date="Fri, 05 Jul 2030 00:00:00 GMT", rule-id="private%20rule""#,
                         "x-amz-replication-status": "COMPLETE"]
        case .malformed: ["x-amz-object-lock-mode": "missing", "x-amz-object-lock-retain-until-date": "2030-27-05T10:00:00Z",
                          "x-amz-object-lock-legal-hold": "NULL", "x-amz-object-lock-event-hold": "ON",
                          "x-amz-object-lock-event-hold-duration-days": "25", "x-amz-object-lock-event-hold-duration-years": "3",
                          "x-amz-expiration": #"expiry-date="Sat, 05 Jul 2030 00:00:00 GMT", rule-id="example""#,
                          "x-amz-replication-status": "ASSUMED"]
        case .omitted, .unnumbered: [:]
        }
        let fixture = ObjectTagFixture(mode == .unnumbered ? .unnumbered : .current, objectLockHeaders: headers)
        let session = S3BucketSession(generatedRequest: { try await fixture.send($0, maximum: $1) })
        let target = try S3BucketTarget(endpoint: "", bucket: "generated-bucket", prefix: "", region: "eu-west-2", service: .amazon)
        let access = try S3AccessKey(id: "generated-key", secret: "generated-secret", sessionToken: "")
        let page = try await session.connect(to: target, using: access)
        let item = try #require(page.items.first)
        #expect(page.canCheckObjectVersionMetadata(item))
        await #expect(throws: S3Failure.changed) { try await session.objectLockStatus(for: item, in: page, confirming: { false }) }
        #expect(await fixture.reads == ["list"])
        if mode == .unnumbered {
            await #expect(throws: S3Failure.objectLockRequiresVersion) { try await session.objectLockStatus(for: item, in: page) }
        } else {
            let report = try await session.objectLockStatus(for: item, in: page)
            if mode == .reported {
                #expect(report.mode == .compliance && report.legalHold == .off && report.eventHold == .on)
                #expect(report.eventHoldDuration == .days(25))
                #expect(report.replication == .completed)
                let date = try #require(report.retainUntil)
                #expect(abs(date.timeIntervalSince1970 - 1_909_476_000.123) < 0.001)
                #expect(report.lifecycleExpiry == Date(timeIntervalSince1970: 1_909_440_000))
            } else {
                #expect(report.mode == nil && report.retainUntil == nil && report.legalHold == nil && report.eventHoldDuration == nil)
                #expect(report.eventHold == (mode == .malformed ? .on : nil))
                #expect(report.lifecycleExpiry == nil && report.replication == nil)
            }
        }
        #expect(await fixture.reads == ["list", "head"])
        await session.disconnect()
    }

    @Test func acceptsOnlyTheAmazonLifecycleHeaderFields() {
        let valid = S3ObjectLockStatus(headers: [
            "x-amz-expiration": #"rule-id="rule%20name", expiry-date="Fri, 05 Jul 2030 00:00:00 GMT""#,
            "x-amz-replication-status": "REPLICA"
        ])
        #expect(valid.lifecycleExpiry != nil && valid.replication == .replica)
        for wire in ["NotImplemented", #"expiry-date="Fri, 05 Jul 2030 00:00:00 GMT""#,
                     #"expiry-date="Fri, 05 Jul 2030 00:00:00 GMT", expiry-date="other""#,
                     #"expiry-date="Fri, 05 Jul 2030 00:00:00 GMT", rule-id="""#] {
            #expect(S3ObjectLockStatus(headers: ["x-amz-expiration": wire]).lifecycleExpiry == nil)
        }
    }

    private actor ObjectTagFixture {
        let mode: ObjectTagCase
        let objectLockHeaders: [String: String]
        private(set) var reads: [String] = []
        init(_ mode: ObjectTagCase, objectLockHeaders: [String: String] = [:]) {
            self.mode = mode
            self.objectLockHeaders = objectLockHeaders
        }

        func send(_ request: URLRequest, maximum: Int) throws -> (Int, Data, [String: String]) {
            let url = try #require(request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) })
            let query = url.queryItems ?? []
            try #require(url.host == "s3.eu-west-2.amazonaws.com" && request.httpBody == nil)
            if url.path == "/generated-bucket", request.httpMethod == "GET",
               query.contains(.init(name: "list-type", value: "2")) {
                reads.append("list")
                let row = "<Contents><Key>A.txt</Key><Size>5</Size><ETag>\"observed\"</ETag><StorageClass>GLACIER</StorageClass></Contents>"
                return (200, Data(S3BucketTests.xml(prefix: "", elements: row, continuation: nil).utf8), [:])
            }
            try #require(url.path == "/generated-bucket/A.txt")
            if request.httpMethod == "HEAD", maximum == 0, query.isEmpty {
                try #require(request.value(forHTTPHeaderField: "If-Match") == "\"observed\"")
                let version = mode == .unnumbered ? "null" : mode == .changed && reads.contains("tags") ? "v-next" : "v-one"
                reads.append("head")
                let headers = ["Content-Length": "5", "ETag": "\"observed\"", "x-amz-version-id": version]
                return (200, Data(), headers.merging(objectLockHeaders) { original, _ in original })
            }
            try #require(request.httpMethod == "GET" && maximum == S3ObjectTags.maximumBytes
                && query == [.init(name: "tagging", value: ""), .init(name: "versionId", value: "v-one")])
            reads.append("tags")
            if mode == .denied { return (403, Data(), [:]) }
            let body = "<Tagging xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\"><TagSet><Tag><Key>Project</Key><Value>Fixture</Value></Tag></TagSet></Tagging>"
            return (200, Data(body.utf8), ["x-amz-version-id": mode == .wrongReplyVersion ? "v-other" : "v-one"])
        }
    }

    @Test func checksOneScopedBucketAccessWithoutInstallingAConnection() async throws {
        let session = S3BucketSession(generatedRequest: { request, limit in
            let fields = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems } ?? []
            let maximumKeys = try #require(fields.first { $0.name == "max-keys" }?.value)
            #expect(fields.contains(.init(name: "prefix", value: "Archive/")))
            #expect(request.url?.host == "s3.eu-west-2.amazonaws.com" && request.url?.path == "/generated-bucket")
            #expect(request.httpMethod == "GET" && request.httpBody == nil)
            #expect(request.value(forHTTPHeaderField: "x-amz-expected-bucket-owner") == "123456789012")
            #expect(limit == (maximumKeys == "1" ? 32 << 10 : 512 << 10))
            guard ["1", "100"].contains(maximumKeys) else { throw S3Failure.unexpectedReply }
            let body = Data("""
                <ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">
                <Name>generated-bucket</Name><EncodingType>url</EncodingType><Delimiter>%2F</Delimiter>
                <Prefix>Archive%2F</Prefix><IsTruncated>false</IsTruncated></ListBucketResult>
                """.utf8)
            return (200, body, [:])
        })
        let target = try S3BucketTarget(endpoint: "", bucket: "generated-bucket", prefix: "Archive", region: "eu-west-2",
            expectedBucketOwner: "123456789012", service: .amazon)
        let key = try S3AccessKey(id: "generated-key", secret: "generated-secret", sessionToken: "")
        try await session.testConnection(to: target, using: key)
        let page = try await session.connect(to: target, using: key)
        #expect(page.folder.isRoot && page.items.isEmpty)
        await #expect(throws: S3Failure.changed) { try await session.testConnection(to: target, using: key) }
        await session.disconnect()
        let denied = S3BucketSession(generatedRequest: { _, _ in (403, Data(), [:]) })
        await #expect(throws: S3Failure.accessDenied) { try await denied.testConnection(to: target, using: key) }
    }
    #endif

    private static func bucketCatalog(_ rows: String, continuation: String = "") -> Data {
        Data("""
            <ListAllMyBucketsResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">
            <Owner><ID>generated-bucket-owner</ID></Owner><Buckets>\(rows)</Buckets>\(continuation)
            </ListAllMyBucketsResult>
            """.utf8)
    }

    static let objectName = "Note +% & Text.txt"
    private static let objectPath = "/generated-bucket/Chosen%2BFolder/Note%20%2B%25%20%26%20Text.txt"
    private static let bytes = Data("Generated S3 object.\n".utf8)
    private static let tag = "\"exact-version\""

    #if DEBUG
    enum ArchiveRead: CaseIterable, Sendable {
        case archived, restoring, malformed, expired, downloaded, large, lateExpiry, changedVersion, otherProvider
    }

    @Test(arguments: ArchiveRead.allCases)
    func archivedS3ObjectsUseMetadataBeforeASeparateCheckedRestoredDownload(_ mode: ArchiveRead) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let history = root.appendingPathComponent("History")
        let engine = RecoverableFileOperations(journalDirectory: history, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let fixture = ArchiveFixture(mode)
        let session = S3BucketSession(allowingServerChanges: false, generatedRequest: { try await fixture.send($0, limit: $1) })
        let service: S3ObjectStorageService = mode == .otherProvider ? .compatible : .amazon
        let target = try S3BucketTarget(endpoint: "https://archive.example.test", bucket: "generated-bucket",
            prefix: "Chosen+Folder", region: "us-east-1", service: service)
        let key = try S3AccessKey(id: "generated-key", secret: "generated-secret", sessionToken: "")
        let page = try await session.connect(to: target, using: key)
        let row = try #require(page.items.first)
        let output = root.appendingPathComponent("Restored.txt")
        #expect(!row.canReadText && !row.canDownload)
        await #expect(throws: S3Failure.unsupportedObject) {
            try await session.prepareDownload(row, in: page, to: output, using: engine, chosenCloudRoots: [], retaining: true)
        }
        if mode == .otherProvider {
            #expect(!row.canCheckArchiveAvailability)
            await #expect(throws: S3Failure.archiveDownloadUnavailable) { try await session.checkArchiveAvailability(row, in: page) }
            #expect(await fixture.heads == 0)
            #expect(await fixture.media == 0)
            return
        }
        let review = try await session.checkArchiveAvailability(row, in: page)
        #expect(row.canCheckArchiveAvailability && review.matches(row, in: page))
        #expect(await fixture.heads == 1)
        #expect(await fixture.media == 0)
        switch mode {
        case .archived: #expect(review.availability == .archived && !review.canDownload)
        case .restoring: #expect(review.availability == .restoring && !review.canDownload)
        case .malformed: #expect(review.availability == .unreported && !review.canDownload)
        case .expired: #expect(review.availability == .expired && !review.canDownload)
        default: #expect(review.canDownload && review.requiresDownloadStaging == (mode == .large))
        }
        if mode == .downloaded || mode == .large {
            let occupied = root.appendingPathComponent("Occupied.txt")
            try Self.bytes.write(to: occupied, options: .withoutOverwriting)
            await #expect(throws: FileOperationFailure.conflict) {
                try await session.prepareRestoredArchiveDownload(review, for: row, in: page, to: occupied,
                    using: engine, chosenCloudRoots: [], retaining: true)
            }
            #expect(await fixture.heads == 1)
            let staging = root.appendingPathComponent("Private Stage", isDirectory: true)
            if mode == .large {
                await #expect(throws: S3Failure.downloadStagingUnavailable) {
                    try await session.prepareRestoredArchiveDownload(review, for: row, in: page, to: output,
                        using: engine, chosenCloudRoots: [], retaining: true)
                }
                #expect(await fixture.heads == 1)
                try await PrivateStateDirectory(directory: staging).prepare()
            }
            let plan = try await session.prepareRestoredArchiveDownload(review, for: row, in: page, to: output,
                using: engine, chosenCloudRoots: [], retaining: true, stagingIn: mode == .large ? staging : nil)
            let result = await engine.performReceivedFile(plan)
            #expect(result.result.disposition == .succeeded)
            #expect(try Data(contentsOf: output) == fixture.bytes)
            #expect(try output.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil)
            let cold = RecoverableFileOperations(journalDirectory: history, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
            #expect(await cold.undo(recordID: try #require(result.recordID)).result.disposition == .succeeded)
            #expect(try Data(contentsOf: occupied) == Self.bytes)
        } else {
            let failure: S3Failure = mode == .changedVersion ? .changed : .archiveDownloadUnavailable
            await #expect(throws: failure) {
                try await session.prepareRestoredArchiveDownload(review, for: row, in: page, to: output,
                    using: engine, chosenCloudRoots: [], retaining: true)
            }
        }
        #expect(!FileManager.default.fileExists(atPath: output.path))
        #expect(await fixture.media == (mode == .downloaded || mode == .large ? 1 : 0))
    }

    private actor ArchiveFixture {
        let mode: ArchiveRead
        let bytes: Data
        private(set) var heads = 0
        private(set) var media = 0

        init(_ mode: ArchiveRead) {
            self.mode = mode
            bytes = mode == .large ? Data(repeating: 0x71, count: (16 << 20) + 13) : S3BucketTests.bytes
        }

        func send(_ request: URLRequest, limit: Int) throws -> (Int, Data, [String: String]) {
            let url = try #require(request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) })
            try #require(request.httpBody == nil)
            let expectedHost = mode == .otherProvider ? "archive.example.test" : "s3.us-east-1.amazonaws.com"
            try #require(url.host == expectedHost)
            if url.percentEncodedPath == "/generated-bucket" {
                try #require(request.httpMethod == "GET" && url.queryItems?.contains(.init(name: "prefix", value: "Chosen+Folder/")) == true)
                let body =
                    "<Contents><Key>Chosen%2BFolder%2FNote%20%2B%25%20%26%20Text.txt</Key><ETag>\(S3BucketTests.tag)</ETag><Size>\(bytes.count)</Size>"
                    + "<StorageClass>GLACIER</StorageClass></Contents>"
                return (200, Data(S3BucketTests.xml(prefix: "Chosen%2BFolder%2F", elements: body, continuation: nil).utf8), [:])
            }
            try #require(url.percentEncodedPath == S3BucketTests.objectPath && url.query == nil
                && request.value(forHTTPHeaderField: "If-Match") == S3BucketTests.tag && mode != .otherProvider)
            if request.httpMethod == "HEAD" { heads += 1 }
            let expiry = mode == .expired || mode == .lateExpiry && heads >= 2
                ? "Wed, 01 Jan 2020 00:00:00 GMT" : "Fri, 01 Jan 2100 00:00:00 GMT"
            let version = mode == .changedVersion && heads >= 2 ? "replaced-but-same-etag" : "archived-version"
            var headers = ["ETag": S3BucketTests.tag, "Content-Length": String(bytes.count), "x-amz-version-id": version,
                "x-amz-storage-class": "GLACIER"]
            switch mode {
            case .archived: break
            case .restoring: headers["x-amz-restore"] = #"ongoing-request="true""#
            case .malformed: headers["x-amz-restore"] = #"ongoing-request="false", expiry-date="not a date""#
            default: headers["x-amz-restore"] = "ongoing-request=\"false\", expiry-date=\"\(expiry)\""
            }
            if request.httpMethod == "HEAD", limit == 0 { return (200, Data(), headers) }
            try #require(request.httpMethod == "GET" && (mode == .downloaded || mode == .large) && limit == bytes.count)
            media += 1
            return (200, bytes, headers)
        }
    }

    enum ArchiveRestore: CaseIterable, Sendable {
        case accepted, lostReply, renewed, alreadyRestoring, versionChanged, unversioned, cancelled, readOnly, noConsent
    }

    @Test(arguments: ArchiveRestore.allCases)
    func requestsOneConfirmedVersionAndRetainsUncertainS3RestoreActivity(_ mode: ArchiveRestore) async throws {
        let state = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: state) }
        try await PrivateStateDirectory(directory: state).prepare()
        let history = S3ArchiveRestoreHistory(stateDirectory: state)
        let fixture = ArchiveRestoreFixture(mode)
        let session = S3BucketSession(allowingArchiveRestores: mode != .readOnly,
            generatedRequest: { try await fixture.send($0, limit: $1) })
        let target = try S3BucketTarget(endpoint: "", bucket: "generated-bucket", prefix: "Chosen+Folder", region: "us-east-1",
            expectedBucketOwner: "123456789012", service: .amazon)
        let key = try S3AccessKey(id: "generated-key", secret: "generated-secret", sessionToken: "")
        if mode == .readOnly {
            await #expect(throws: S3Failure.archiveRestoreUnavailable) {
                try await session.connect(to: target, using: key, permittingArchiveRestoreRequests: true)
            }
        }
        let page = try await session.connect(to: target, using: key, permittingArchiveRestoreRequests: mode != .readOnly && mode != .noConsent)
        let row = try #require(page.items.first)
        let review = try await session.checkArchiveAvailability(row, in: page)
        #expect(review.canRequestRestore == (mode != .unversioned))

        switch mode {
        case .accepted, .lostReply, .renewed:
            let result = try await session.requestArchiveRestore(review, for: row, in: page, history: history, confirming: { true })
            #expect(result == (mode == .accepted ? .accepted : .needsReview))
            let cold = S3BucketSession(allowingArchiveRestores: true, generatedRequest: { try await fixture.send($0, limit: $1) })
            let bucketRoot = try S3BucketTarget(endpoint: "", bucket: "generated-bucket", prefix: "", region: "us-east-1",
                expectedBucketOwner: "123456789012", service: .amazon)
            let reopened = try await cold.connect(to: bucketRoot, using: key, permittingArchiveRestoreRequests: true)
            let record = try #require(try await cold.pendingArchiveRestores(in: reopened, history: history).first)
            #expect(record.displayName == "Chosen+Folder › \(Self.objectName)")
            #expect(try await cold.checkArchiveRestore(record, in: reopened, history: history) == .restoring)
            #expect(await fixture.versionHeads == 1)

            let current = try await cold.open(try #require(reopened.items.first), in: reopened)
            let currentRow = try #require(current.items.first)
            let currentReview = try await cold.checkArchiveAvailability(currentRow, in: current)
            await #expect(throws: S3Failure.archiveRestoreNeedsReview) {
                try await cold.requestArchiveRestore(currentReview, for: currentRow, in: current, history: history, confirming: { true })
            }
            let other = S3BucketSession(allowingArchiveRestores: true, generatedRequest: { try await fixture.send($0, limit: $1) })
            let foreignKey = try S3AccessKey(id: "different-access", secret: "generated-secret", sessionToken: "")
            let foreign = try await other.connect(to: target, using: foreignKey)
            #expect(try await other.pendingArchiveRestores(in: foreign, history: history).isEmpty)
            await #expect(throws: S3Failure.changed) { try await other.clearArchiveRestore(record, in: foreign, history: history) }
            if mode == .lostReply {
                await #expect(throws: S3Failure.changed) {
                    try await other.checkArchiveRestore(record, in: foreign, history: history)
                }
                let reader = S3BucketSession(allowingArchiveRestores: true, generatedRequest: { try await fixture.send($0, limit: $1) })
                let readPage = try await reader.connect(to: target, using: key, permittingNewObjects: false)
                #expect(readPage.canReviewArchiveRestores && !readPage.canUpload && !readPage.allowsArchiveRestoreRequests)
                let pending = try #require(try await reader.pendingArchiveRestores(in: readPage, history: history).first)
                #expect(pending.id == record.id)
                #expect(try await reader.checkArchiveRestore(pending, in: readPage, history: history) == .restoring)
                let refreshed = try await reader.list(readPage.folder)
                await #expect(throws: S3Failure.changed) {
                    try await reader.checkArchiveRestore(pending, in: readPage, history: history)
                }
                let refreshedRow = try #require(refreshed.items.first)
                let refreshedReview = try await reader.checkArchiveAvailability(refreshedRow, in: refreshed)
                await #expect(throws: S3Failure.archiveRestoreUnavailable) {
                    try await reader.requestArchiveRestore(refreshedReview, for: refreshedRow, in: refreshed, history: history) { true }
                }
                #expect(await fixture.versionHeads == 2)
                for (owner, prefix) in [("987654321012", "Chosen+Folder"), ("123456789012", "Unrelated")] {
                    let unrelated = ArchiveRestoreFixture(.accepted, expectedOwner: owner)
                    let view = S3BucketSession(allowingArchiveRestores: true, generatedRequest: { try await unrelated.send($0, limit: $1) })
                    let scope = try S3BucketTarget(endpoint: "", bucket: "generated-bucket", prefix: prefix, region: "us-east-1",
                        expectedBucketOwner: owner, service: .amazon)
                    let listed = try await view.connect(to: scope, using: key, permittingNewObjects: false)
                    #expect(try await view.pendingArchiveRestores(in: listed, history: history).isEmpty)
                    await #expect(throws: S3Failure.changed) {
                        try await view.checkArchiveRestore(record, in: listed, history: history)
                    }
                    let requests = await (unrelated.posts, unrelated.versionHeads)
                    #expect(requests.0 == 0 && requests.1 == 0)
                }
                try await reader.clearArchiveRestore(pending, in: refreshed, history: history)
            } else {
                try await cold.clearArchiveRestore(record, in: current, history: history)
            }
            #expect(try await cold.pendingArchiveRestores(in: current, history: history).isEmpty)
            #expect(await fixture.posts == 1)
        case .alreadyRestoring, .versionChanged, .unversioned, .cancelled, .readOnly, .noConsent:
            let failure: S3Failure = switch mode {
            case .versionChanged, .cancelled: .changed
            default: .archiveRestoreUnavailable
            }
            await #expect(throws: failure) {
                try await session.requestArchiveRestore(review, for: row, in: page, history: history, confirming: { mode != .cancelled })
            }
            if mode != .readOnly {
                #expect(try await session.pendingArchiveRestores(in: page, history: history).isEmpty)
            }
            #expect(await fixture.posts == 0)
            #expect(await fixture.versionHeads == 0)
        }
    }

    private actor ArchiveRestoreFixture {
        let mode: ArchiveRestore
        private(set) var posts = 0
        private(set) var versionHeads = 0
        private var heads = 0
        private let version = "fixed+archive/version="
        private let expectedOwner: String

        init(_ mode: ArchiveRestore, expectedOwner: String = "123456789012") {
            self.mode = mode
            self.expectedOwner = expectedOwner
        }

        func send(_ request: URLRequest, limit: Int) throws -> (Int, Data, [String: String]) {
            let url = try #require(request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) })
            try #require(url.host == "s3.us-east-1.amazonaws.com"
                && request.value(forHTTPHeaderField: "x-amz-expected-bucket-owner") == expectedOwner
                && request.value(forHTTPHeaderField: "x-amz-request-payer") == nil)
            if url.percentEncodedPath == "/generated-bucket" {
                try #require(request.httpMethod == "GET" && request.httpBody == nil)
                let prefix = url.queryItems?.first(where: { $0.name == "prefix" })?.value ?? ""
                if prefix.isEmpty {
                    let folder = "<CommonPrefixes><Prefix>Chosen%2BFolder%2F</Prefix></CommonPrefixes>"
                    return (200, Data(S3BucketTests.xml(prefix: "", elements: folder, continuation: nil).utf8), [:])
                }
                if prefix == "Unrelated/" {
                    return (200, Data(S3BucketTests.xml(prefix: "Unrelated%2F", elements: "", continuation: nil).utf8), [:])
                }
                try #require(prefix == "Chosen+Folder/")
                let elements = """
                    <Contents><Key>Chosen%2BFolder%2FNote%20%2B%25%20%26%20Text.txt</Key><ETag>\(S3BucketTests.tag)</ETag>
                    <Size>\(S3BucketTests.bytes.count)</Size><StorageClass>GLACIER</StorageClass></Contents>
                    """
                return (200, Data(S3BucketTests.xml(prefix: "Chosen%2BFolder%2F", elements: elements, continuation: nil).utf8), [:])
            }
            try #require(url.percentEncodedPath == S3BucketTests.objectPath)
            let boundVersion = URLQueryItem(name: "versionId", value: version)
            if request.httpMethod == "POST" {
                try #require(url.queryItems == [.init(name: "restore", value: ""), boundVersion]
                    && url.percentEncodedQuery == "restore=&versionId=fixed%2Barchive%2Fversion%3D")
                try #require(request.value(forHTTPHeaderField: "Content-Type") == "application/xml"
                    && request.value(forHTTPHeaderField: "Authorization")?.contains("content-type;host;x-amz-content-sha256;") == true)
                let xml = """
                    <RestoreRequest xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Days>1</Days><GlacierJobParameters><Tier>Standard</Tier></GlacierJobParameters></RestoreRequest>
                    """
                try #require(request.httpBody == Data(xml.utf8) && limit == 4 << 10)
                posts += 1
                if mode == .lostReply { throw S3Failure.unavailable }
                return (mode == .renewed ? 200 : 202, Data(), [:])
            }
            try #require(request.httpMethod == "HEAD" && request.httpBody == nil && limit == 0
                && request.value(forHTTPHeaderField: "If-Match") == S3BucketTests.tag)
            var headers = ["ETag": S3BucketTests.tag, "Content-Length": String(S3BucketTests.bytes.count),
                "x-amz-storage-class": "GLACIER", "x-amz-version-id": mode == .unversioned ? "null" : version]
            if url.queryItems == [boundVersion] {
                versionHeads += 1
                headers["x-amz-restore"] = #"ongoing-request="true""#
            } else {
                try #require(url.query == nil)
                heads += 1
                if mode == .alreadyRestoring && heads == 3 { headers["x-amz-restore"] = #"ongoing-request="true""# }
                if mode == .versionChanged && heads == 3 { headers["x-amz-version-id"] = "new-version-same-data" }
            }
            return (200, Data(), headers)
        }
    }

    enum FolderRead: CaseIterable, Sendable { case checked, archived, overlappingPaths, changedVersion, changedInventory }

    @Test(arguments: FolderRead.allCases)
    func downloadsOnlyTheReviewedS3Folder(_ mode: FolderRead) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let state = root.appendingPathComponent("Private state", isDirectory: true)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let history = state.appendingPathComponent("History")
        let engine = RecoverableFileOperations(journalDirectory: history, protecting: [state], prefersPrivateTransferStorage: true,
            receivedFolderPublicQuarantinePolicy: .sourceQualification)
        let fixture = FolderDownloadFixture(mode)
        let session = S3BucketSession(allowingServerChanges: false, generatedRequest: { try await fixture.send($0, limit: $1) })
        let target = try S3BucketTarget(endpoint: "", bucket: "generated-bucket", prefix: "Reviewed", region: "us-east-1", service: .amazon)
        let key = try S3AccessKey(id: "generated-key", secret: "generated-secret", sessionToken: "")
        let page = try await session.connect(to: target, using: key)
        let row = try #require(page.items.first)
        #expect(page.canDownloadFolder(row) && row.name == "Folder")
        let output = root.appendingPathComponent("Local", isDirectory: true)
        if mode == .archived || mode == .overlappingPaths {
            await #expect(throws: S3Failure.folderDownloadUnavailable) {
                try await session.inspectFolderDownload(row, in: page)
            }
            #expect(await fixture.heads == 0)
            #expect(await fixture.media == 0)
            return
        }
        let folder = try await session.inspectFolderDownload(row, in: page)
        #expect(folder.fileCount == 1 && folder.folderCount == 2 && folder.logicalBytes == Self.bytes.count)
        #expect(await fixture.media == 0)
        if mode == .checked {
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
            await #expect(throws: FileOperationFailure.conflict) {
                try await session.prepareFolderDownload(folder, in: page, to: output, using: engine, chosenCloudRoots: [], retaining: true)
            }
            #expect(await fixture.media == 0)
            try FileManager.default.removeItem(at: output)
        } else {
            await #expect(throws: S3Failure.changed) {
                try await session.prepareFolderDownload(folder, in: page, to: output, using: engine, chosenCloudRoots: [], retaining: true)
            }
            #expect(await fixture.media == 1)
            #expect(!FileManager.default.fileExists(atPath: output.path))
            return
        }
        let plan = try await session.prepareFolderDownload(folder, in: page, to: output, using: engine, chosenCloudRoots: [], retaining: true)
        let result = await engine.performReceivedDirectory(plan)
        #expect(result.result.disposition == .succeeded)
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: root.path)) == ["Local", "Private state"])
        let nested = output.appendingPathComponent("Nested", isDirectory: true)
        let empty = output.appendingPathComponent("Empty", isDirectory: true)
        let file = nested.appendingPathComponent("Data.txt")
        #expect(try Data(contentsOf: file) == Self.bytes)
        #expect(try FileManager.default.contentsOfDirectory(atPath: empty.path).isEmpty)
        for member in [output, nested, empty, file] {
            #expect(try member.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil)
        }
        let cold = RecoverableFileOperations(journalDirectory: history, protecting: [state], prefersPrivateTransferStorage: true,
            receivedFolderPublicQuarantinePolicy: .sourceQualification)
        let undone = await cold.undo(recordID: try #require(result.recordID))
        #expect(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output.path))
    }

    private actor FolderDownloadFixture {
        let mode: FolderRead
        private(set) var media = 0
        private(set) var heads = 0

        init(_ mode: FolderRead) { self.mode = mode }

        func send(_ request: URLRequest, limit: Int) throws -> (Int, Data, [String: String]) {
            let url = try #require(request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) })
            let bucket = "/generated-bucket"
            let parent = "Reviewed", selected = "Reviewed%2FFolder%2F"
            let method = request.httpMethod ?? "GET"
            try #require(url.host == "s3.us-east-1.amazonaws.com" && request.httpBody == nil)
            if url.percentEncodedPath == bucket {
                try #require(method == "GET" && request.value(forHTTPHeaderField: "If-Match") == nil)
                let query = url.queryItems ?? []
                let listing: String
                if query.contains(.init(name: "delimiter", value: "/")) {
                    try #require(query.contains(.init(name: "prefix", value: parent + "/")))
                    listing = S3BucketTests.xml(prefix: "Reviewed%2F",
                        elements: "<CommonPrefixes><Prefix>\(selected)</Prefix></CommonPrefixes>", continuation: nil)
                } else {
                    try #require(query.contains(.init(name: "prefix", value: parent + "/Folder/")))
                    func object(_ key: String, bytes: Int, archived: Bool = false) -> String {
                        "<Contents><Key>\(selected)\(key)</Key><Size>\(bytes)</Size><ETag>\(S3BucketTests.tag)</ETag>"
                            + (archived ? "<StorageClass>GLACIER</StorageClass>" : "") + "</Contents>"
                    }
                    var elements = object("", bytes: 0) + object("Empty%2F", bytes: 0)
                        + object("Nested%2FData.txt", bytes: S3BucketTests.bytes.count, archived: mode == .archived)
                    if mode == .overlappingPaths { elements += object("Nested", bytes: 4) }
                    if mode == .changedInventory && media > 0 { elements += object("New%2F", bytes: 0) }
                    listing = S3BucketTests.xml(prefix: selected, elements: elements, continuation: nil, grouped: false)
                }
                return (200, Data(listing.utf8), [:])
            }
            try #require(url.percentEncodedPath == bucket + "/Reviewed/Folder/Nested/Data.txt"
                && url.query == nil && request.value(forHTTPHeaderField: "If-Match") == S3BucketTests.tag)
            let version = mode == .changedVersion && media > 0 ? "new-version" : "first-version"
            let headers = ["Content-Length": String(S3BucketTests.bytes.count), "ETag": S3BucketTests.tag, "x-amz-version-id": version]
            if method == "HEAD", limit == 0 { heads += 1; return (200, Data(), headers) }
            try #require(method == "GET" && limit == S3BucketTests.bytes.count)
            media += 1
            return (200, S3BucketTests.bytes, headers)
        }
    }

    @Test(arguments: [S3ObjectStorageService.hetzner, .scaleway])
    func hostedObjectStorageSignsThePublishedScopedRoute(_ service: S3ObjectStorageService) async throws {
        let hetzner = service == .hetzner, region = hetzner ? "nbg1" : "pl-waw"
        let bytes = Self.bytes, tag = Self.tag
        let host = hetzner ? "generated-bucket.nbg1.your-objectstorage.com" : "s3.pl-waw.scw.cloud"
        let listing = hetzner ? "/" : "/generated-bucket"
        let object = (hetzner ? "" : listing) + "/Reviewed/Checked.txt"
        let session = S3BucketSession(allowingServerChanges: false, generatedRequest: { request, limit in
            let route = try #require(request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) })
            #expect(route.host == host && route.scheme == "https" && request.httpBody == nil)
            let authorization = try #require(request.value(forHTTPHeaderField: "Authorization"))
            #expect(authorization.contains("/\(region)/s3/aws4_request") && request.value(forHTTPHeaderField: "x-amz-expected-bucket-owner") == nil)
            if route.percentEncodedPath == listing {
                #expect(request.httpMethod == "GET" && route.queryItems?.contains(.init(name: "prefix", value: "Reviewed/")) == true)
                let item = "<Contents><Key>Reviewed%2FChecked.txt</Key><ETag>\(tag)</ETag><Size>\(bytes.count)</Size></Contents>"
                return (200, Data(Self.xml(prefix: "Reviewed%2F", elements: item, continuation: nil).utf8), [:])
            }
            #expect(route.percentEncodedPath == object && route.query == nil)
            #expect(request.value(forHTTPHeaderField: "If-Match") == tag && request.value(forHTTPHeaderField: "Accept-Encoding") == "identity")
            let headers = ["Content-Length": String(bytes.count), "ETag": tag]
            if request.httpMethod == "HEAD", limit == 0 { return (200, Data(), headers) }
            #expect(request.httpMethod == "GET" && limit == bytes.count)
            return (200, bytes, headers)
        })
        let target = try S3BucketTarget(endpoint: "", bucket: "generated-bucket", prefix: "Reviewed", region: region, service: service)
        let key = try S3AccessKey(id: "generated-key", secret: "generated-secret", sessionToken: "")
        let page = try await session.connect(to: target, using: key)
        let selected = try #require(page.items.first)
        #expect(page.service == service && !page.canUpload && !selected.canCopyToNextcloud && !selected.requiresDownloadStaging)
        let text = try await session.readTextForComparison(selected, in: page)
        #expect(text.contents.encoded == bytes)
        await session.disconnect()
    }
    #endif

    @Test func matchesThePublishedAWSSignatureVector() throws {
        // The access key and secret below are AWS's public example values.
        let example = try S3AccessKey(id: "AKIAIOSFODNN7EXAMPLE", secret: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY", sessionToken: "")
        let date = try Date.ISO8601FormatStyle().parse("2013-05-24T00:00:00Z")
        let url = try #require(URL(string: "https://examplebucket.s3.amazonaws.com/test.txt"))
        let request = try S3SignatureV4.sign("GET", url: url, host: "examplebucket.s3.amazonaws.com", region: "us-east-1", access: example,
            headers: ["range": "bytes=0-9"], now: date)
        let auth = try #require(request.value(forHTTPHeaderField: "Authorization"))
        #expect(auth.hasSuffix("SignedHeaders=host;range;x-amz-content-sha256;x-amz-date,Signature=f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41"))
        #expect(S3SignatureV4.encode("x+é%/y", keepingSlashes: true) == "x%2B%C3%A9%25/y")
    }

    @Test func refusesAmbiguousAuthorityAndPrefixInputs() throws {
        for address in ["http://s3.example", "https://user@s3.example", "https://s3.example/bucket?token=generated",
                        "https://s3.example/path/", "https://s3.example/#fragment"] {
            #expect(throws: S3Failure.invalidEndpoint) {
                try S3BucketTarget(endpoint: address, bucket: "generated-bucket", prefix: "", region: "us-east-1")
            }
        }
        for prefix in ["/", "/Reports", "Reports/../other", "Reports//other", "Reports\\other"] {
            #expect(throws: S3Failure.invalidPrefix) {
                try S3BucketTarget(endpoint: "https://s3.example", bucket: "generated-bucket", prefix: prefix, region: "us-east-1")
            }
        }
    }

    #if DEBUG
    enum Read: CaseIterable, Sendable { case exact, weakTag, changedHead, redirect, changedVersion }

    @Test func readOnlyS3RefusesWriteSetupAndSignsSpacesReads() async throws {
        let fixture = Fixture(mode: .exact, spaces: true)
        let session = S3BucketSession(allowingServerChanges: false, generatedRequest: { request, maximum in
            try await fixture.send(request, maximum: maximum)
        })
        let target = try S3BucketTarget(endpoint: "https://ignored.example.test", bucket: "generated-bucket",
            prefix: "Chosen+Folder", region: "nyc3", service: .digitalOcean)
        let key = try S3AccessKey(id: "generated-access", secret: "generated-secret", sessionToken: "")
        let writeEnabled = try S3BucketTarget(endpoint: "", bucket: "generated-bucket", prefix: "Chosen+Folder",
            region: "us-east-1", expectedBucketOwner: "123456789012", service: .amazon)
        await #expect(throws: S3Failure.uploadUnavailable) { try await session.connect(to: writeEnabled, using: key) }
        #expect(await fixture.methods.isEmpty)
        let page = try await session.connect(to: target, using: key)
        #expect(!page.canUpload && !page.canReviewUploads)
        let row = try #require(page.items.last)
        #expect(!row.canCopyToNextcloud)
        await #expect(throws: S3Failure.unsupportedObject) { try await session.nextcloudCopySource(row, in: page) }
        let result = try await session.readTextForComparison(row, in: page)
        #expect(result.contents.encoded == Self.bytes)
        #expect(await fixture.methods == ["GET", "GET", "HEAD", "GET", "HEAD"])
        await session.disconnect()
    }

    @Test func amazonBucketOwnerCanBeCheckedWithoutAdmittingWrites() async throws {
        let target = try S3BucketTarget(endpoint: "", bucket: "generated-bucket", prefix: "",
            region: "us-east-1", expectedBucketOwner: "123456789012", service: .amazon)
        let key = try S3AccessKey(id: "generated-access", secret: "generated-secret", sessionToken: "")
        let wire = ReadOnlyAmazonListing()
        let session = S3BucketSession(allowingArchiveRestores: true, generatedRequest: { request, _ in try await wire.send(request) })
        await #expect(throws: S3Failure.archiveRestoreUnavailable) {
            try await session.connect(to: target, using: key, permittingNewObjects: false, permittingArchiveRestoreRequests: true)
        }
        let page = try await session.connect(to: target, using: key, permittingNewObjects: false)
        #expect(page.reconnectIdentity.target == target && !page.reconnectIdentity.permitsNewObjects)
        #expect(!page.canUpload && !page.canReviewUploads && !page.allowsArchiveRestoreRequests)
        let child = try #require(page.items.first { $0.isFolder })
        let opened = try await session.openFolderInNewTab(child, in: page, confirming: { true })
        #expect(page.permitsFolderTab(opened.page, for: child, selecting: nil))
        #expect(!opened.page.canUpload && opened.page.reconnectIdentity == page.reconnectIdentity)
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        await #expect(throws: S3Failure.uploadUnavailable) {
            try await session.createEmptyItem(.textFile, named: "Refused.txt", in: page,
                history: S3UploadHistory(stateDirectory: root), confirming: { true })
        }
        await session.disconnect()
        await #expect(throws: S3Failure.changed) {
            try await session.connect(to: target, using: key, matching: page.reconnectIdentity)
        }
        let reopened = try await session.connect(to: target, using: key, matching: page.reconnectIdentity, permittingNewObjects: false)
        #expect(reopened.reconnectIdentity == page.reconnectIdentity && !reopened.canReviewUploads)
        #expect(await wire.requests == 3)
    }

    private actor ReadOnlyAmazonListing {
        private(set) var requests = 0

        func send(_ request: URLRequest) throws -> (Int, Data, [String: String]) {
            guard let url = request.url, url.host == "s3.us-east-1.amazonaws.com", url.path == "/generated-bucket",
                  request.httpMethod == "GET", request.httpBody == nil,
                  request.value(forHTTPHeaderField: "x-amz-expected-bucket-owner") == "123456789012",
                  request.value(forHTTPHeaderField: "Authorization")?.contains("x-amz-expected-bucket-owner") == true,
                  let fields = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                  let prefix = fields.first(where: { $0.name == "prefix" })?.value,
                  prefix.isEmpty || prefix == "Child/" else { throw S3Failure.unexpectedReply }
            requests += 1
            let sample = if prefix.isEmpty { "<CommonPrefixes><Prefix>Child%2F</Prefix></CommonPrefixes>" }
                else { "<Contents><Key>Child%2FReadme.txt</Key><Size>7</Size><ETag>\"exact\"</ETag></Contents>" }
            return (200, Data(S3BucketTests.xml(prefix: S3SignatureV4.encode(prefix), elements: sample, continuation: nil).utf8), [:])
        }
    }

    @Test func savedAmazonBucketReopensTheExactReadOnlyTarget() async throws {
        let target = try S3BucketTarget(endpoint: "", bucket: "generated-bucket", prefix: "",
            region: "us-east-1", expectedBucketOwner: "123456789012", service: .amazon)
        let access = try S3AccessKey(id: "generated-access", secret: "generated-secret", sessionToken: "")
        let temporary = try S3AccessKey(id: "generated-access", secret: "generated-secret", sessionToken: "generated-temporary")
        let backend = GeneratedLoginKeychain()
        let vault = S3SavedConnection(backend: backend)
        let anotherProfile = S3SavedConnection(backend: backend, service: "traverse.generated.another-profile")
        let wire = ReadOnlyAmazonListing()
        let session = S3BucketSession(generatedRequest: { request, _ in try await wire.send(request) })
        await #expect(throws: S3Failure.savedConnectionUnavailable) {
            try await vault.remember(.init(target: target, key: temporary), nickname: "Temporary")
        }
        let page = try await session.connect(to: target, using: access, permittingNewObjects: false)
        let shortcut = try await session.rememberReadOnlyConnection(page, in: vault, nickname: "  Archive  ")
        #expect(shortcut.nickname == "Archive")
        #expect(try await vault.savedShortcut() == shortcut)
        #expect(try await anotherProfile.savedShortcut() == nil)
        #expect(backend.credentialReadCount == 0)
        await #expect(throws: S3Failure.savedConnectionExists) {
            try await session.rememberReadOnlyConnection(page, in: vault, nickname: "Replacement")
        }
        await session.disconnect()

        let saved = S3BucketSession(allowingServerChanges: false, generatedRequest: { request, _ in try await wire.send(request) })
        let reopened = try await saved.connectSaved(shortcut, from: vault)
        #expect(reopened.reconnectIdentity == page.reconnectIdentity)
        #expect(!reopened.canUpload && !reopened.canReviewUploads && !reopened.allowsArchiveRestoreRequests)
        #expect(backend.credentialReadCount == 1)
        await saved.disconnect()

        try await vault.forget(matching: shortcut)
        let replacement = try await vault.remember(.init(target: target, key: access), nickname: "Archive")
        #expect(replacement != shortcut)
        await #expect(throws: S3Failure.savedConnectionMissing) { try await saved.connectSaved(shortcut, from: vault) }
        await #expect(throws: S3Failure.savedConnectionMissing) { try await vault.forget(matching: shortcut) }
        #expect(backend.credentialReadCount == 1)
        #expect(await wire.requests == 2)

        let changing = S3BucketSession(generatedRequest: { request, _ in
            try await vault.forget(matching: replacement)
            return try await wire.send(request)
        })
        await #expect(throws: S3Failure.savedConnectionMissing) { try await changing.connectSaved(replacement, from: vault) }
        #expect(try await vault.savedShortcut() == nil)
        #expect(await wire.requests == 3)
    }

    @Test func savedCloudflareBucketKeepsItsOwnAccountEndpointAndReadOnlyAccess() async throws {
        let host = String(repeating: "a", count: 32) + ".eu.r2.cloudflarestorage.com"
        let target = try S3BucketTarget(endpoint: "https://" + host, bucket: "generated-bucket",
            prefix: "Reports", region: "auto", service: .cloudflare)
        let writable = try S3BucketTarget(endpoint: target.address, bucket: target.bucket, prefix: target.firstPrefix,
            region: target.region, service: .cloudflare, allowingCloudflareNewFiles: true)
        let aws = try S3BucketTarget(endpoint: "", bucket: target.bucket, prefix: target.firstPrefix, region: "us-east-1",
            expectedBucketOwner: "123456789012", service: .amazon)
        let access = try S3AccessKey(id: "generated-access", secret: "generated-secret", sessionToken: "")
        let backend = GeneratedLoginKeychain()
        let amazon = S3SavedConnection(backend: backend)
        let cloudflare = S3SavedConnection(backend: backend, provider: .cloudflare)
        let awsShortcut = try await amazon.remember(.init(target: aws, key: access), nickname: "AWS Reports")
        await #expect(throws: S3Failure.savedConnectionUnavailable) {
            try await cloudflare.remember(.init(target: writable, key: access), nickname: "Writable")
        }
        let wire = ReadOnlyCloudflareListing(host: host)
        let session = S3BucketSession(allowingServerChanges: false, generatedRequest: { request, _ in try await wire.send(request) })
        let opened = try await session.connect(to: target, using: access)
        let shortcut = try await session.rememberReadOnlyConnection(opened, in: cloudflare, nickname: "  R2 Reports  ")
        #expect(shortcut.provider == .cloudflare && shortcut.nickname == "R2 Reports")
        #expect(try await amazon.savedShortcut() == awsShortcut)
        #expect(try await cloudflare.savedShortcut() == shortcut)
        #expect(backend.credentialReadCount == 0)
        await session.disconnect()
        await #expect(throws: S3Failure.savedConnectionMissing) { try await session.connectSaved(shortcut, from: amazon) }
        await #expect(throws: S3Failure.savedConnectionMissing) { try await cloudflare.forget(matching: awsShortcut) }
        #expect(backend.credentialReadCount == 0)
        #expect(await wire.requests == 1)
        let reopened = try await session.connectSaved(shortcut, from: cloudflare)
        #expect(reopened.reconnectIdentity == opened.reconnectIdentity)
        #expect(!reopened.canUpload && !reopened.canReviewUploads && !reopened.allowsArchiveRestoreRequests)
        #expect(backend.credentialReadCount == 1)
        #expect(await wire.requests == 2)
        try await cloudflare.forget(matching: shortcut)
        #expect(try await amazon.savedShortcut() == awsShortcut)
        await session.disconnect()
    }

    private actor ReadOnlyCloudflareListing {
        let host: String
        private(set) var requests = 0

        init(host: String) { self.host = host }

        func send(_ request: URLRequest) throws -> (Int, Data, [String: String]) {
            guard let url = request.url, url.host == host, url.path == "/generated-bucket",
                  request.httpMethod == "GET", request.httpBody == nil,
                  request.value(forHTTPHeaderField: "x-amz-expected-bucket-owner") == nil,
                  request.value(forHTTPHeaderField: "Authorization")?.contains("/auto/s3/") == true,
                  let fields = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                  fields.contains(where: { $0.name == "prefix" && $0.value == "Reports/" }) else {
                throw S3Failure.unexpectedReply
            }
            requests += 1
            return (200, Data(S3BucketTests.xml(prefix: "Reports%2F", elements: "", continuation: nil).utf8), [:])
        }
    }

    @Test func comparisonPinsTheObservedVersionAcrossChecksAndRefresh() async throws {
        let fixture = Fixture(mode: .exact)
        let session = S3BucketSession(generatedRequest: { request, maximum in try await fixture.send(request, maximum: maximum) })
        let target = try S3BucketTarget(endpoint: "https://s3.example.test:8443", bucket: "generated-bucket",
            prefix: "Chosen+Folder", region: "auto")
        let access = try S3AccessKey(id: "generated-access", secret: "generated-secret", sessionToken: "one+temporary=token")
        let page = try await session.connect(to: target, using: access)
        let item = try #require(page.items.last)
        let snapshot = try await session.readTextForComparison(item, in: page)
        #expect(snapshot.contents.encoded == Self.bytes)
        try await session.validateTextComparison(snapshot, item: item, in: page)
        await fixture.replaceVersionKeepingTag()
        await #expect(throws: S3Failure.changed) { try await session.validateTextComparison(snapshot, item: item, in: page) }
        await #expect(throws: S3Failure.changed) { try await session.readTextForComparison(item, in: page, matching: snapshot) }
        #expect(await fixture.methods == ["GET", "GET", "HEAD", "GET", "HEAD", "HEAD", "HEAD", "HEAD"])
        await session.disconnect()
    }

    @Test func reconnectBindsScopeAndKeyBeforeStartingProviderRequests() async throws {
        let fixture = Fixture(mode: .exact)
        let reconnectFixture = Fixture(mode: .exact)
        let target = try S3BucketTarget(endpoint: "https://s3.example.test:8443", bucket: "generated-bucket",
            prefix: "Chosen+Folder", region: "auto")
        let alternate = try S3BucketTarget(endpoint: target.address, bucket: target.bucket, prefix: "Elsewhere", region: target.region)
        let correct = try S3AccessKey(id: "generated-access", secret: "generated-secret", sessionToken: "one+temporary=token")
        let wrongKey = try S3AccessKey(id: "different-access", secret: "generated-secret", sessionToken: "one+temporary=token")
        let original = S3BucketSession(generatedRequest: { request, maximum in try await fixture.send(request, maximum: maximum) })
        let before = try await original.connect(to: target, using: correct)
        let fresh = S3BucketSession(generatedRequest: { request, maximum in try await reconnectFixture.send(request, maximum: maximum) })
        await #expect(throws: S3Failure.reconnectKeyChanged) {
            try await fresh.connect(to: target, using: wrongKey, matching: before.reconnectIdentity)
        }
        await #expect(throws: S3Failure.changed) {
            try await fresh.connect(to: alternate, using: correct, matching: before.reconnectIdentity)
        }
        #expect(await reconnectFixture.methods.isEmpty)
        await original.disconnect()
        let after = try await fresh.connect(to: target, using: correct, matching: before.reconnectIdentity)
        #expect(after.reconnectIdentity == before.reconnectIdentity && after.folder.isRoot
            && after.folder.connectionID != before.folder.connectionID)
    }

    @Test(arguments: Read.allCases)
    func listsOnlyTheChosenPrefixAndReadsAnExactObject(_ mode: Read) async throws {
        let fixture = Fixture(mode: mode)
        let session = S3BucketSession(generatedRequest: { request, maximum in try await fixture.send(request, maximum: maximum) })
        let target = try S3BucketTarget(endpoint: "https://s3.example.test:8443", bucket: "generated-bucket", prefix: "Chosen+Folder", region: "auto")
        let key = try S3AccessKey(id: "generated-access", secret: "generated-secret", sessionToken: "one+temporary=token")
        let page = try await session.connect(to: target, using: key)
        #expect(page.folder.isRoot && !page.isIncomplete && page.items.map(\.name) == ["Checked Child", Self.objectName])
        let item = try #require(page.items.last)
        switch mode {
        case .exact:
            #expect(try await session.readText(item, in: page).encoded == Self.bytes)
            #expect(await fixture.methods == ["GET", "GET", "HEAD", "GET", "HEAD"])
        case .weakTag:
            await #expect(throws: S3Failure.unsupportedObject) { try await session.readText(item, in: page) }
            #expect(await fixture.methods == ["GET", "GET"])
        case .changedHead:
            await #expect(throws: S3Failure.changed) { try await session.readText(item, in: page) }
            #expect(await fixture.methods == ["GET", "GET", "HEAD"])
        case .redirect:
            await #expect(throws: S3Failure.differentEndpoint) { try await session.readText(item, in: page) }
            #expect(await fixture.methods == ["GET", "GET", "HEAD", "GET"])
        case .changedVersion:
            await #expect(throws: S3Failure.changed) { try await session.readText(item, in: page) }
            #expect(await fixture.methods == ["GET", "GET", "HEAD", "GET", "HEAD"])
        }
        await session.disconnect()
        await #expect(throws: S3Failure.changed) { try await session.readText(item, in: page) }
    }

    @Test func rejectsAListingForAnotherBucketOrPrefixAndDoesNotReadContent() async throws {
        let client = S3BucketSession(generatedRequest: { request, _ in
            #expect(request.httpMethod == "GET" && request.url?.path == "/generated-bucket")
            let substituted = Self.xml(prefix: "", elements: "<CommonPrefixes><Prefix>Elsewhere%2F</Prefix></CommonPrefixes>", continuation: nil)
            return (200, Data(substituted.utf8), [:])
        })
        let target = try S3BucketTarget(endpoint: "https://s3.example.test:8443", bucket: "generated-bucket", prefix: "Chosen+Folder", region: "auto")
        let access = try S3AccessKey(id: "generated-access", secret: "generated-secret", sessionToken: "")
        await #expect(throws: S3Failure.unexpectedReply) { try await client.connect(to: target, using: access) }
    }

    @Test func amazonNameSearchUsesOnlyPrefixMetadataAndOpensTheSameListedObject() async throws {
        let fixture = NameSearchFixture(.exact)
        let session = S3BucketSession(generatedRequest: { request, _ in try await fixture.send(request) })
        let target = try S3BucketTarget(endpoint: "", bucket: "generated-bucket", prefix: "Reports+2026", region: "us-east-1",
            expectedBucketOwner: "123456789012", service: .amazon)
        let key = try S3AccessKey(id: "generated-access", secret: "generated-secret", sessionToken: "")
        let scope = try await session.connect(to: target, using: key)
        #expect(scope.canUpload)
        await #expect(throws: S3Failure.changed) { try await session.findNames("Report/North", in: scope) }
        await #expect(throws: S3Failure.changed) { try await session.findNames("report", in: scope, confirming: { false }) }
        #expect(await fixture.calls == 1)
        let results = try await session.findNames(" REPORT ", in: scope)
        #expect(results.folder.nameSearch == "REPORT" && results.path.dropLast().last == scope.folder
            && !results.canUpload && !results.canReviewUploads && !results.isIncomplete)
        #expect(results.items.map(\.name) == ["Report.txt", "Report.txt"]
            && results.items.compactMap(\.containingPath) == ["Reports+2026/North", "Reports+2026/South"])
        let hit = try #require(results.items.first)
        #expect(hit.canShowInFolder && !hit.canDownload && !hit.canReadText && !hit.canDuplicate)
        await #expect(throws: S3Failure.unsupportedObject) { try await session.readText(hit, in: results) }
        await fixture.changeDestinationRevision()
        await #expect(throws: S3Failure.changed) { try await session.openContainingFolder(hit, in: results) }
        await fixture.changeDestinationRevision()
        let opened = try await session.openContainingFolder(hit, in: results)
        #expect(opened.page.prefix == "Reports+2026/North/" && opened.page.folder.nameSearch == nil
            && opened.page.items.first?.id == opened.selectedID && opened.page.items.first?.canDownload == true)
        await #expect(throws: S3Failure.changed) { try await session.openContainingFolder(hit, in: results) }
        let refreshedSearch = try await session.list(results.folder)
        #expect(refreshedSearch.items.count == 2 && refreshedSearch.id != results.id)
        await #expect(throws: S3Failure.changed) { try await session.openContainingFolder(hit, in: refreshedSearch) }
        #expect(await fixture.calls == 7)
    }

    enum NameSearchMode: CaseIterable, Sendable { case exact, outsidePrefix, repeatedCursor, oversizedSearch, unexpectedGrouping }

    @Test(arguments: [NameSearchMode.outsidePrefix, .repeatedCursor, .oversizedSearch, .unexpectedGrouping])
    func amazonNameSearchRejectsWrongWireShapeAndReportsItsScanLimit(_ mode: NameSearchMode) async throws {
        let fixture = NameSearchFixture(mode)
        let session = S3BucketSession(generatedRequest: { request, _ in try await fixture.send(request) })
        let target = try S3BucketTarget(endpoint: "", bucket: "generated-bucket", prefix: "Reports+2026", region: "us-east-1",
            expectedBucketOwner: "123456789012", service: .amazon)
        let key = try S3AccessKey(id: "generated-access", secret: "generated-secret", sessionToken: "")
        let scope = try await session.connect(to: target, using: key)
        if mode == .oversizedSearch {
            let results = try await session.findNames("REPORT", in: scope)
            #expect(results.isIncomplete && results.items.count == 5)
            #expect(await fixture.calls == 6)
        } else {
            await #expect(throws: S3Failure.unexpectedReply) { try await session.findNames("REPORT", in: scope) }
            #expect(await fixture.calls == (mode == .repeatedCursor ? 3 : 2))
        }
    }
    #endif

    @Test func uploadRequiresTheExactAWSScopeAndOwner() throws {
        for (endpoint, bucket) in [("https://s3.example.test", "generated-bucket"),
            ("https://s3.us-east-1.amazonaws.com:8443", "generated-bucket"),
            ("https://s3.us-east-1.amazonaws.com.example.test", "generated-bucket"),
            ("https://s3.us-east-1.amazonaws.com", "placeholder--x-s3"),
            ("https://s3.us-east-1.amazonaws.com", "placeholder-s3alias")] {
            #expect(throws: S3Failure.unsupportedUploadEndpoint) {
                try S3BucketTarget(endpoint: endpoint, bucket: bucket, prefix: "Chosen+Folder", region: "us-east-1",
                    expectedBucketOwner: "000000000001")
            }
        }
        #expect(throws: S3Failure.invalidBucketOwner) {
            try S3BucketTarget(endpoint: "https://s3.us-east-1.amazonaws.com", bucket: "generated-bucket", prefix: "",
                region: "us-east-1", expectedBucketOwner: "12345")
        }
    }

    #if DEBUG
    enum Upload: CaseIterable, Sendable { case created, preExisting, lateConflict, lostResponse, replacedMarker, readOnly }
    enum Duplicate: CaseIterable, Sendable { case verified, changedSource, embeddedError, lostReply, wrongCopyVersion, occupied }
    enum ServerDuplicate: CaseIterable, Sendable {
        case verified, noVersion, compositeChecksum, changedSource, embeddedError, lostReply, wrongDestinationDigest
    }

    @Test(arguments: Upload.allCases)
    func uploadCreatesOnlyOneKeyAndKeepsUnconfirmedOutcomes(_ mode: Upload) async throws {
        let fixtureRoot = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: fixtureRoot) }
        let local = fixtureRoot.appendingPathComponent("Local.txt")
        try Self.bytes.write(to: local, options: .withoutOverwriting)
        let source = try await S3UploadSource.observe(local, excluding: [], retaining: true)
        let history = S3UploadHistory(stateDirectory: fixtureRoot)
        let wire = UploadFixture(mode: mode)
        let target = try S3BucketTarget(endpoint: "https://s3.us-east-1.amazonaws.com", bucket: "generated-bucket",
            prefix: "Chosen+Folder", region: "us-east-1", expectedBucketOwner: mode == .readOnly ? nil : "000000000001")
        let key = try S3AccessKey(id: "generated-key", secret: "generated-secret", sessionToken: "")
        let session = S3BucketSession(generatedRequest: { try await wire.send($0, maximum: $1) })
        let displayed = try await session.connect(to: target, using: key)
        #expect(displayed.prefix == "Chosen+Folder/" && displayed.canUpload == (mode != .readOnly))
        let name = Self.objectName
        if mode == .preExisting || mode == .readOnly {
            let failure: S3Failure = mode == .preExisting ? .nameInUse : .uploadUnavailable
            await #expect(throws: failure) {
                try await session.upload(source, named: name, in: displayed, excluding: [], history: history) { true }
            }
            #expect(await wire.methods == ["LIST"])
            return
        }
        await #expect(throws: S3Failure.changed) {
            try await session.upload(source, named: name, in: displayed, excluding: [], history: history) { false }
        }
        #expect(await wire.methods == ["LIST"])
        let outcome = try await session.upload(source, named: name, in: displayed, excluding: [], history: history) { true }
        #expect(await wire.puts == 1)
        #expect(try Data(contentsOf: local) == Self.bytes)
        let pending = try await session.pendingUploads(in: displayed, history: history)
        switch mode {
        case .created:
            #expect(outcome == .created && pending.isEmpty)
            #expect(await wire.methods == ["LIST", "LIST", "LIST", "PUT", "HEAD", "GET", "HEAD"])
        case .lateConflict:
            #expect(outcome == .nameInUse && pending.isEmpty)
            #expect(await wire.methods == ["LIST", "LIST", "LIST", "PUT", "HEAD"])
        case .lostResponse, .replacedMarker:
            #expect(outcome == .needsReview && pending.count == 1)
            await session.disconnect()
            let cold = S3BucketSession(generatedRequest: { try await wire.send($0, maximum: $1) })
            let reconnected = try await cold.connect(to: target, using: key)
            let record = try #require(try await cold.pendingUploads(in: reconnected, history: history).first)
            #expect(record.name == name)
            let checked = try await cold.checkUpload(record, in: reconnected, history: history)
            #expect(checked == (mode == .lostResponse ? .matchingObject : .differentObject))
            try await cold.clearUpload(record, in: reconnected, history: history)
            #expect(try await cold.pendingUploads(in: reconnected, history: history).isEmpty)
            #expect(await wire.puts == 1)
        case .preExisting, .readOnly: break
        }
    }

    @Test(arguments: [Upload.created, .lostResponse])
    func largerLocalUploadRemainsSingleAndCanBeVerifiedCold(_ mode: Upload) async throws {
        let area = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: area) }
        let bytes = Data(repeating: 0xa3, count: 5 << 20)
        let local = area.appendingPathComponent("Large.bin")
        let small = area.appendingPathComponent("Small.txt")
        try bytes.write(to: local, options: .withoutOverwriting)
        try Self.bytes.write(to: small, options: .withoutOverwriting)
        let source = try await S3UploadSource.observe(local, excluding: [], retaining: true)
        let second = try await S3UploadSource.observe(small, excluding: [], retaining: true)
        let history = S3UploadHistory(stateDirectory: area)
        let wire = UploadFixture(mode: mode, uploadBytes: bytes, offersNestedFolders: true)
        let target = try S3BucketTarget(endpoint: "", bucket: "generated-bucket", prefix: "Chosen+Folder", region: "us-east-1",
            expectedBucketOwner: "000000000001", service: .amazon)
        let key = try S3AccessKey(id: "generated-key", secret: "generated-secret", sessionToken: "")
        let session = S3BucketSession(generatedRequest: { try await wire.send($0, maximum: $1) })
        let root = try await session.connect(to: target, using: key)
        let displayed = try await session.list(try #require(root.items.first(where: { $0.name == "Nested +" })?.folder))
        let before = await wire.methods
        await #expect(throws: S3Failure.invalidUploadGroup) {
            try await session.uploadLocalFiles([source, second], in: displayed, excluding: [], history: history,
                confirming: { true }, reporting: { _, _ in })
        }
        #expect(await wire.methods == before)
        let result = try await session.upload(source, named: Self.objectName, in: displayed, excluding: [], history: history) { true }
        #expect(result == (mode == .created ? .created : .needsReview))
        #expect(try Data(contentsOf: local) == bytes)
        await session.disconnect()
        let cold = S3BucketSession(generatedRequest: { try await wire.send($0, maximum: $1) })
        let reopened = try await cold.connect(to: target, using: key)
        let records = try await cold.pendingUploads(in: reopened, history: history)
        if mode == .created {
            #expect(records.isEmpty)
        } else {
            let record = try #require(records.first)
            #expect(records.count == 1 && record.intent.version == 4 && record.intent.byteCount == bytes.count)
            #expect(record.displayName == "Nested + › " + Self.objectName)
            #expect(try await cold.checkUpload(record, in: reopened, history: history) == .matchingObject)
        }
        #expect(await wire.puts == 1)
    }

    @Test(arguments: Duplicate.allCases)
    func nativeDuplicateUsesSourceVersionAndExclusiveDestination(_ mode: Duplicate) async throws {
        let area = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: area) }
        let history = S3UploadHistory(stateDirectory: area)
        let target = try S3BucketTarget(endpoint: "https://s3.us-east-1.amazonaws.com", bucket: "generated-bucket",
            prefix: "Chosen+Folder", region: "us-east-1", expectedBucketOwner: "000000000001", service: .amazon)
        let key = try S3AccessKey(id: "generated-key", secret: "generated-secret", sessionToken: "")
        let wire = UploadFixture(mode: .created, includesOriginal: true, copying: mode)
        let session = S3BucketSession(generatedRequest: { try await wire.send($0, maximum: $1) })
        let page = try await session.connect(to: target, using: key)
        let item = try #require(page.items.first { $0.name == "Original.txt" })
        #expect(item.canDuplicate)
        await #expect(throws: S3Failure.invalidUploadName) {
            try await session.duplicate(item, named: "original.TXT", in: page, history: history) { true }
        }
        if mode == .changedSource {
            await #expect(throws: S3Failure.changed) {
                try await session.duplicate(item, named: Self.objectName, in: page, history: history) { true }
            }
            #expect(await wire.puts == 0)
            #expect(try await session.pendingUploads(in: page, history: history).isEmpty)
            return
        }
        let result = try await session.duplicate(item, named: Self.objectName, in: page, history: history) { true }
        #expect(await wire.puts == 1)
        let records = try await session.pendingUploads(in: page, history: history)
        if mode == .verified {
            #expect(result == .created && records.isEmpty)
            #expect(await wire.methods == ["LIST", "LIST", "HEAD", "GET", "HEAD", "LIST", "HEAD", "PUT", "HEAD", "GET", "HEAD", "HEAD"])
        } else {
            #expect(result == .needsReview && records.count == 1)
            await session.disconnect()
            let cold = S3BucketSession(generatedRequest: { try await wire.send($0, maximum: $1) })
            let reopened = try await cold.connect(to: target, using: key)
            let record = try #require(try await cold.pendingUploads(in: reopened, history: history).first)
            let verdict = try await cold.checkUpload(record, in: reopened, history: history)
            switch mode {
            case .lostReply, .wrongCopyVersion: #expect(verdict == .matchingObject)
            case .embeddedError: #expect(verdict == .missingObject)
            case .occupied: #expect(verdict == .differentObject)
            default: Issue.record("Unexpected duplicate recovery case")
            }
            #expect(await wire.puts == 1)
        }
    }

    @Test(arguments: ServerDuplicate.allCases)
    func duplicatesLargeVersionedS3ObjectUsingOnlyCheckedServerSHA256(_ mode: ServerDuplicate) async throws {
        let area = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: area) }
        let history = S3UploadHistory(stateDirectory: area)
        let target = try S3BucketTarget(endpoint: "https://s3.us-east-1.amazonaws.com", bucket: "generated-bucket",
            prefix: "Chosen+Folder", region: "us-east-1", expectedBucketOwner: "000000000001", service: .amazon)
        let key = try S3AccessKey(id: "generated-key", secret: "generated-secret", sessionToken: "")
        let wire = UploadFixture(mode: .created, includesOriginal: true, serverCopy: mode)
        let session = S3BucketSession(generatedRequest: { try await wire.send($0, maximum: $1) })
        let page = try await session.connect(to: target, using: key)
        let item = try #require(page.items.first { $0.name == "Original.txt" })
        #expect(!item.canDuplicate && !item.canDownload && item.canDuplicateWithServerChecksum)
        let duplicate = { try await session.duplicate(item, named: Self.objectName, in: page, history: history) { true } }
        switch mode {
        case .noVersion, .compositeChecksum:
            await #expect(throws: S3Failure.serverCopyUnavailable) { try await duplicate() }
        case .changedSource:
            await #expect(throws: S3Failure.changed) { try await duplicate() }
        case .verified:
            #expect(try await duplicate() == .created)
            #expect(await wire.methods == ["LIST", "LIST", "HEAD", "LIST", "HEAD", "PUT", "HEAD", "HEAD", "HEAD"])
        case .embeddedError, .lostReply, .wrongDestinationDigest:
            #expect(try await duplicate() == .needsReview)
        }
        let sent = mode != .noVersion && mode != .compositeChecksum && mode != .changedSource
        let pending = mode == .embeddedError || mode == .lostReply || mode == .wrongDestinationDigest
        #expect(await wire.puts == (sent ? 1 : 0))
        #expect(!(await wire.methods).contains("GET"))
        #expect(try await session.pendingUploads(in: page, history: history).count == (pending ? 1 : 0))
        await session.disconnect()
        guard pending else { return }
        let cold = S3BucketSession(generatedRequest: { try await wire.send($0, maximum: $1) })
        let reopened = try await cold.connect(to: target, using: key)
        let record = try #require(try await cold.pendingUploads(in: reopened, history: history).first)
        #expect(record.intent.usesServerChecksum && record.intent.byteCount == (96 << 20))
        let state = try await cold.checkUpload(record, in: reopened, history: history)
        #expect(state == (mode == .lostReply ? .matchingObject : mode == .embeddedError ? .missingObject : .differentObject))
        #expect(await wire.puts == 1)
        #expect(!(await wire.methods).contains("GET"))
    }

    @Test(arguments: [Upload.created, .lostResponse], [false, true])
    func editorDraftKeepsTheOriginalVersionAndPublishesOneNewKey(_ mode: Upload, emptyDraft: Bool) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let history = S3UploadHistory(stateDirectory: root)
        let edited = try TextDocumentValue.original(emptyDraft ? Data() : Data("Edited local draft.\n".utf8))
        let wire = UploadFixture(mode: mode, includesOriginal: true, uploadBytes: edited.encoded)
        let target = try S3BucketTarget(endpoint: "", bucket: "generated-bucket", prefix: "Chosen+Folder",
            region: "us-east-1", expectedBucketOwner: "000000000001", service: .amazon)
        let key = try S3AccessKey(id: "generated-key", secret: "generated-secret", sessionToken: "")
        let session = S3BucketSession(generatedRequest: { try await wire.send($0, maximum: $1) })
        let initial = try await session.connect(to: target, using: key)
        let item = try #require(initial.items.first)
        let draft = try await session.readEditorDraft(item, in: initial)
        #expect(draft.contents.encoded == Self.bytes)
        let refreshed = try await session.list(initial.folder)
        #expect(refreshed.showsOriginal(for: draft))
        #expect(try await session.readDraftOriginal(draft, in: refreshed).encoded == Self.bytes)
        await #expect(throws: S3Failure.invalidUploadName) {
            try await session.publishTextCopy(edited, named: "original.TXT", of: draft, in: refreshed, history: history) { true }
        }
        await wire.setOriginalVersion("same-etag-replacement")
        await #expect(throws: S3Failure.changed) {
            try await session.publishTextCopy(edited, named: Self.objectName, of: draft, in: refreshed, history: history) { true }
        }
        #expect(try await session.pendingUploads(in: refreshed, history: history).isEmpty)
        #expect(await wire.puts == 0)

        await wire.setOriginalVersion("original")
        let result = try await session.publishTextCopy(edited, named: Self.objectName, of: draft, in: refreshed, history: history) { true }
        #expect(result == (mode == .created ? .created : .needsReview))
        #expect(try await session.readDraftOriginal(draft, in: refreshed).encoded == Self.bytes)
        if mode == .lostResponse {
            await session.disconnect()
            let cold = S3BucketSession(generatedRequest: { try await wire.send($0, maximum: $1) })
            let current = try await cold.connect(to: target, using: key)
            #expect(!current.showsOriginal(for: draft))
            let record = try #require(try await cold.pendingUploads(in: current, history: history).first)
            #expect(record.intent.emptyItem == (emptyDraft ? .textFile : nil))
            #expect(try await cold.checkUpload(record, in: current, history: history) == .matchingObject)
        }
        #expect(await wire.puts == 1)
    }

    @Test func aNestedUploadUsesItsExactObjectKeyAndKeepsReviewWithinTheAccountAndPrefix() async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("Input.txt")
        try Self.bytes.write(to: file, options: .withoutOverwriting)
        let source = try await S3UploadSource.observe(file, excluding: [], retaining: true)
        let history = S3UploadHistory(stateDirectory: root)
        let wire = UploadFixture(mode: .lostResponse, offersNestedFolders: true)
        let target = try S3BucketTarget(endpoint: "https://s3.us-east-1.amazonaws.com", bucket: "generated-bucket",
            prefix: "Chosen+Folder", region: "us-east-1", expectedBucketOwner: "000000000001")
        let key = try S3AccessKey(id: "generated-key", secret: "generated-secret", sessionToken: "")
        let session = S3BucketSession(generatedRequest: { try await wire.send($0, maximum: $1) })
        let listing = try await session.connect(to: target, using: key)
        let child = try #require(listing.items.first { $0.name == "Nested +" }?.folder)
        let unrelated = try #require(listing.items.first { $0.name == "Another" }?.folder)
        let page = try await session.list(child)
        #expect(page.canUpload && page.prefix == "Chosen+Folder/Nested +/")
        let outcome = try await session.upload(source, named: Self.objectName, in: page, excluding: [], history: history) { true }
        #expect(outcome == .needsReview)
        let pending = try await session.pendingUploads(in: page, history: history)
        let exact = try #require(pending.first)
        #expect(pending.count == 1 && exact.intent.version == 2 && exact.displayName == "Nested + › " + Self.objectName)
        let other = try await session.list(unrelated)
        #expect(try await session.pendingUploads(in: other, history: history).isEmpty)
        await #expect(throws: S3Failure.changed) { try await session.checkUpload(exact, in: other, history: history) }
        await #expect(throws: S3Failure.changed) { try await session.clearUpload(exact, in: other, history: history) }
        await session.disconnect()
        let cold = S3BucketSession(generatedRequest: { try await wire.send($0, maximum: $1) })
        let reopened = try await cold.connect(to: target, using: key)
        #expect(try await cold.pendingUploads(in: reopened, history: history).map(\.id) == [exact.id])
        #expect(try await cold.checkUpload(exact, in: reopened, history: history) == .matchingObject)
        try await cold.clearUpload(exact, in: reopened, history: history)
        #expect(await wire.puts == 1)
        #expect(try await cold.pendingUploads(in: reopened, history: history).isEmpty)
        await cold.disconnect()
    }

    enum EmptyCreate: CaseIterable, Sendable { case text, folder, occupiedChild, lateChild, lateMarker, lostReply, readOnly }

    @Test(arguments: [S3ObjectStorageService.amazon, .cloudflare], EmptyCreate.allCases)
    func createsCheckedEmptyFilesAndFolderMarkers(_ service: S3ObjectStorageService, _ mode: EmptyCreate) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let history = S3UploadHistory(stateDirectory: root)
        let cloudflare = service == .cloudflare
        let kind: S3EmptyItemKind = mode == .text || mode == .lostReply && !cloudflare ? .textFile : .folder
        let name = kind == .folder ? "New + Folder" : mode == .text ? "Empty + Note" : "Empty + Note.py"
        let wire = EmptyCreateWire(mode: mode, kind: kind, name: name, cloudflare: cloudflare)
        let target = try S3BucketTarget(endpoint: cloudflare ? "https://" + EmptyCreateWire.cloudflareHost : "",
            bucket: "generated-bucket", prefix: "Chosen+Folder", region: cloudflare ? "auto" : "us-east-1",
            expectedBucketOwner: mode == .readOnly || cloudflare ? nil : "000000000001", service: service,
            allowingCloudflareNewFiles: cloudflare && mode != .readOnly)
        let key = try S3AccessKey(id: "generated-key", secret: "generated-secret", sessionToken: "")
        let session = S3BucketSession(allowingCloudflareNewFiles: cloudflare, generatedRequest: { try await wire.send($0, limit: $1) })
        let page = try await session.connect(to: target, using: key)
        #expect(page.canUploadLocalFolder == (!cloudflare && mode != .readOnly))
        if mode == .readOnly {
            #expect(!page.canCreate(.folder) && !page.canCreate(.textFile))
            await #expect(throws: S3Failure.uploadUnavailable) {
                try await session.createEmptyItem(kind, named: name, in: page, history: history) { true }
            }
            #expect(await wire.calls == ["LIST"])
            return
        }
        await #expect(throws: S3Failure.invalidUploadName) {
            try await session.createEmptyItem(.textFile, named: "outside/name", in: page, history: history) { true }
        }
        await #expect(throws: S3Failure.changed) {
            try await session.createEmptyItem(kind, named: name, in: page, history: history) { false }
        }
        #expect(await wire.calls == ["LIST"])
        if mode == .occupiedChild {
            await #expect(throws: S3Failure.nameInUse) {
                try await session.createEmptyItem(kind, named: name, in: page, history: history) { true }
            }
            #expect(await wire.calls == ["LIST", "LIST", "LIST", "PREFIX"])
            #expect(try await session.pendingUploads(in: page, history: history).isEmpty)
            return
        }
        let outcome = try await session.createEmptyItem(kind, named: name, in: page, history: history) { true }
        #expect(await wire.calls.filter { $0 == "PUT" }.count == 1)
        if mode == .lateMarker {
            #expect(outcome == .nameInUse)
            #expect(await wire.marker == "other-writer")
            #expect(Array(await wire.calls.suffix(2)) == ["PUT", "HEAD"])
            #expect(try await session.pendingUploads(in: page, history: history).isEmpty)
        } else if mode == .lateChild || mode == .lostReply {
            #expect(outcome == .needsReview)
            await session.disconnect()
            let cold = S3BucketSession(allowingCloudflareNewFiles: cloudflare, generatedRequest: { try await wire.send($0, limit: $1) })
            let reopened = try await cold.connect(to: target, using: key)
            let pending = try await cold.pendingUploads(in: reopened, history: history)
            let exact = try #require(pending.first)
            #expect(pending.count == 1 && exact.intent.version == 3 && exact.intent.emptyItem == kind)
            #expect(exact.displayName == name + (kind == .folder ? "/" : ""))
            #expect(try await cold.checkUpload(exact, in: reopened, history: history) == .matchingObject)
            try await cold.clearUpload(exact, in: reopened, history: history)
            #expect(await wire.calls.filter { $0 == "PUT" }.count == 1)
            await cold.disconnect()
        } else {
            let pending = try await session.pendingUploads(in: page, history: history)
            #expect(outcome == .created && pending.isEmpty)
            #expect(await wire.calls == (kind == .folder
                ? ["LIST", "LIST", "LIST", "PREFIX", "PUT", "HEAD", "GET", "HEAD", "PREFIX", "HEAD"]
                : ["LIST", "LIST", "LIST", "PUT", "HEAD", "GET", "HEAD"]))
            let shown = try await session.list(page.folder)
            let row = try #require(shown.items.first)
            #expect(row.name == name && row.isFolder == (kind == .folder))
            let before = await wire.calls
            await #expect(throws: S3Failure.changed) { try await session.openFolderInNewTab(row, in: shown) { false } }
            #expect(await wire.calls == before)
            if kind == .folder {
                await wire.hideChild(true)
                await #expect(throws: S3Failure.changed) { try await session.openFolderInNewTab(row, in: shown) { true } }
                await wire.hideChild(false)
                let branch = try await session.openFolderInNewTab(row, in: shown) { true }
                #expect(branch.page.folder.connectionID != shown.folder.connectionID && branch.page.reconnectIdentity == shown.reconnectIdentity)
                #expect(branch.page.prefix == "Chosen+Folder/New + Folder/" && branch.page.items.isEmpty)
                #expect(branch.page.canUpload == shown.canUpload)
                #expect(try await session.pendingUploads(in: shown, history: history).isEmpty)
                await session.disconnect()
                #expect(try await branch.session.list(branch.page.folder).items.isEmpty)
                #expect(await wire.calls.filter { $0 == "PUT" }.count == 1)
                await branch.session.disconnect()
            } else {
                await #expect(throws: S3Failure.changed) { try await session.openFolderInNewTab(row, in: shown) { true } }
                #expect(await wire.calls == before)
                #expect(try await session.readText(row, in: shown).encoded.isEmpty)
                await session.disconnect()
            }
        }
    }

    enum FolderUpload: CaseIterable, Sendable { case complete, stopped, replacedMarker, lostResponse }

    @MainActor @Test(arguments: FolderUpload.allCases)
    func amazonUploadsAReviewedFlatFolderAndRetainsAnUncertainChild(_ mode: FolderUpload) async throws {
        let area = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: area) }
        let chosen = area.appendingPathComponent("Local Folder", isDirectory: true)
        try FileManager.default.createDirectory(at: chosen, withIntermediateDirectories: false)
        let first = Data("First exact file\n".utf8), second = Data([0, 63, 128, 255])
        try first.write(to: chosen.appendingPathComponent("A.txt"), options: .withoutOverwriting)
        try second.write(to: chosen.appendingPathComponent("B.bin"), options: .withoutOverwriting)
        await #expect(throws: S3Failure.invalidUploadFolder) { try await S3UploadFolder.observe(chosen, excluding: [chosen], retaining: true) }
        let local = try await S3UploadFolder.observe(chosen, excluding: [], retaining: true)
        #expect(local.fileNames == ["A.txt", "B.bin"])
        let wire = FolderUploadWire(mode: mode, payload: ["A.txt": first, "B.bin": second])
        let target = try S3BucketTarget(endpoint: "", bucket: "generated-bucket", prefix: "Chosen+Folder", region: "us-east-1",
            expectedBucketOwner: "000000000001", service: .amazon)
        let key = try S3AccessKey(id: "generated-key", secret: "generated-secret", sessionToken: "")
        let session = S3BucketSession(generatedRequest: { try await wire.send($0, limit: $1) })
        let start = try await session.connect(to: target, using: key)
        let parent = try #require(start.items.first?.folder)
        let page = try await session.list(parent)
        let history = S3UploadHistory(stateDirectory: area)
        var mayContinue = false
        await #expect(throws: S3Failure.changed) {
            try await session.uploadLocalFolder(local, named: "Batch", in: page, excluding: [], history: history,
                confirming: { mayContinue }, reporting: { _, _ in })
        }
        #expect(await wire.puts.isEmpty)
        mayContinue = true
        let result = try await session.uploadLocalFolder(local, named: "Batch", in: page, excluding: [], history: history,
            confirming: { mayContinue }, reporting: { complete, _ in
                if mode == .stopped && complete == 1 { mayContinue = false }
            })
        #expect(result.folder == .created)
        let report = try #require(result.files)
        #expect(report.total == 2 && report.verified == (mode == .complete ? 2 : 1))
        let submitted = await wire.puts
        switch (mode, report.stop) {
        case (.complete, nil):
            #expect(submitted == ["", "A.txt", "B.bin"])
        case (.stopped, .cancelled?):
            #expect(submitted == ["", "A.txt"])
        case (.replacedMarker, .refused(let name, _)?):
            #expect(name == "B.bin" && submitted == ["", "A.txt"])
        case (.lostResponse, .unconfirmed(let name)?):
            #expect(name == "B.bin" && submitted == ["", "A.txt", "B.bin"])
        default: Issue.record("Unexpected selected-folder settlement")
        }
        #expect(try Data(contentsOf: chosen.appendingPathComponent("A.txt")) == first)
        #expect(try Data(contentsOf: chosen.appendingPathComponent("B.bin")) == second)
        await session.disconnect()
        let cold = S3BucketSession(generatedRequest: { try await wire.send($0, limit: $1) })
        let reopened = try await cold.connect(to: target, using: key)
        let exactParent = try #require(reopened.items.first?.folder)
        let visible = try await cold.list(exactParent)
        let pending = try await cold.pendingUploads(in: visible, history: history)
        if mode == .lostResponse {
            #expect(pending.map(\.displayName) == ["Parent › Batch › B.bin"])
            let record = try #require(pending.first)
            #expect(try await cold.checkUpload(record, in: visible, history: history) == .matchingObject)
            try await cold.clearUpload(record, in: visible, history: history)
        } else { #expect(pending.isEmpty) }
        #expect(await wire.puts == submitted)
    }

    private actor FolderUploadWire {
        let mode: FolderUpload
        let payload: [String: Data]
        private let root = "Chosen+Folder/", parent = "Chosen+Folder/Parent/", child = "Chosen+Folder/Parent/Batch/"
        private var records: [String: String] = [:]
        private var firstVerified = false
        private(set) var puts: [String] = []

        init(mode: FolderUpload, payload: [String: Data]) { self.mode = mode; self.payload = payload }

        func occupyFirstName() { records["A.txt"] = "fixture-occupied" }

        func send(_ request: URLRequest, limit: Int) throws -> (Int, Data, [String: String]) {
            let url = try #require(request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) })
            let method = try #require(request.httpMethod)
            #expect(url.host == "s3.us-east-1.amazonaws.com" && request.value(forHTTPHeaderField: "x-amz-expected-bucket-owner") == "000000000001")
            if url.path == "/generated-bucket" {
                let prefix = try #require(url.queryItems?.first(where: { $0.name == "prefix" })?.value)
                let grouped = url.queryItems?.contains(.init(name: "delimiter", value: "/")) == true
                #expect(method == "GET" && request.httpBody == nil && limit == S3Listing.maximumBytes)
                func grouping(_ key: String) -> String { "<CommonPrefixes><Prefix>\(S3SignatureV4.encode(key))</Prefix></CommonPrefixes>" }
                let rows: String
                switch prefix {
                case root: rows = grouping(parent)
                case parent: rows = records[""] == nil ? "" : grouping(child)
                case child:
                    rows = records.keys.sorted().map { key in
                        "<Contents><Key>\(S3SignatureV4.encode(child + key))</Key><Size>\(payload[key]?.count ?? 0)</Size><ETag>\(tag)</ETag></Contents>"
                    }.joined()
                default: throw S3Failure.changed
                }
                return (200, Data(xml(prefix: S3SignatureV4.encode(prefix), elements: rows, continuation: nil, grouped: grouped).utf8), [:])
            }
            let path = "/generated-bucket/" + child
            guard url.path.hasPrefix(path), url.query == nil else { throw S3Failure.changed }
            let member = String(url.path.dropFirst(path.count))
            guard member.isEmpty || payload[member] != nil else { throw S3Failure.changed }
            let bytes = payload[member] ?? Data()
            if method == "PUT" {
                let marker = try #require(request.value(forHTTPHeaderField: S3UploadIntent.markerHeader))
                let checksum = Data(SHA256.hash(data: bytes)).base64EncodedString()
                #expect(records[member] == nil && request.httpBody == bytes && limit == 0)
                #expect(request.value(forHTTPHeaderField: "If-None-Match") == "*"
                    && request.value(forHTTPHeaderField: "x-amz-checksum-sha256") == checksum)
                records[member] = marker
                puts.append(member)
                return (member == "B.bin" && mode == .lostResponse ? 503 : 200, Data(), ["ETag": tag, "x-amz-version-id": "v1"])
            }
            let marker = try #require(records[member])
            let validator = request.value(forHTTPHeaderField: "If-Match")
            #expect(request.httpBody == nil && (validator == tag
                || method == "HEAD" && member == "B.bin" && mode == .lostResponse && validator == nil))
            #expect(method == "HEAD" && limit == 0 || method == "GET" && limit == bytes.count)
            var version = "v1"
            if mode == .replacedMarker, member.isEmpty, method == "HEAD", records["A.txt"] != nil {
                if firstVerified { version = "replacement" }
                firstVerified = true
            }
            return (200, method == "GET" ? bytes : Data(), ["ETag": tag, "Content-Length": String(bytes.count),
                "x-amz-version-id": version, S3UploadIntent.markerHeader: marker])
        }
    }

    @MainActor @Test(arguments: [false, true])
    func amazonFileGroupPreflightsAllNamesBeforeSubmitting(occupied: Bool) async throws {
        let area = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: area) }
        let contents = ["A.txt": Data("First checked copy.".utf8), "B.bin": Data([1, 2, 3])]
        var sources: [S3UploadSource] = []
        for name in ["A.txt", "B.bin"] {
            let file = area.appendingPathComponent(name)
            try #require(contents[name]).write(to: file, options: .withoutOverwriting)
            sources.append(try await S3UploadSource.observe(file, excluding: [], retaining: true))
        }
        let wire = FolderUploadWire(mode: .complete, payload: contents)
        let target = try S3BucketTarget(endpoint: "", bucket: "generated-bucket", prefix: "Chosen+Folder", region: "us-east-1",
            expectedBucketOwner: "000000000001", service: .amazon)
        let credentials = try S3AccessKey(id: "generated-key", secret: "generated-secret", sessionToken: "")
        let session = S3BucketSession(generatedRequest: { try await wire.send($0, limit: $1) })
        let start = try await session.connect(to: target, using: credentials)
        let parent = try #require(start.items.first?.folder)
        let page = try await session.list(parent)
        let history = S3UploadHistory(stateDirectory: area)
        #expect(try await session.createEmptyItem(.folder, named: "Batch", in: page, history: history) { true } == .created)
        let shown = try await session.list(parent)
        let child = try #require(shown.items.first?.folder)
        let selected = try await session.list(child)
        if occupied { await wire.occupyFirstName() }
        await #expect(throws: S3Failure.invalidUploadGroup) {
            try await session.uploadLocalFiles([sources[0], sources[0]], in: selected, excluding: [], history: history,
                confirming: { true }, reporting: { _, _ in })
        }
        let result = try await session.uploadLocalFiles(Array(sources.reversed()), in: selected, excluding: [], history: history,
            confirming: { true }, reporting: { _, _ in })
        if occupied {
            guard case .refused(let name, _)? = result.stop else { Issue.record("Expected a refused group"); return }
            #expect(name == "A.txt" && result.verified == 0)
        } else {
            #expect(result.verified == 2 && result.stop == nil)
        }
        #expect(await wire.puts == (occupied ? [""] : ["", "B.bin", "A.txt"]))
        #expect(try await session.pendingUploads(in: selected, history: history).isEmpty)
    }

    @MainActor @Test func cloudflareFileGroupRefusesOversizeDuplicateAndReadOnlyBeforeSubmission() async throws {
        let area = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: area) }
        let first = area.appendingPathComponent("A.txt"), second = area.appendingPathComponent("B.txt")
        try Data("Generated R2 source".utf8).write(to: first, options: .withoutOverwriting)
        try Data(count: CloudUploadGroupReport.maximumFileBytes + 1).write(to: second, options: .withoutOverwriting)
        let a = try await S3UploadSource.observe(first, excluding: [], retaining: true)
        let b = try await S3UploadSource.observe(second, excluding: [], retaining: true)
        let key = try S3AccessKey(id: "generated-key", secret: "generated-secret", sessionToken: "")
        let history = S3UploadHistory(stateDirectory: area)
        let session = S3BucketSession(allowingCloudflareNewFiles: true, generatedRequest: { request, _ in
            #expect(request.httpMethod == "GET" && request.url?.path == "/generated-bucket")
            return (200, Data("""
                <ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Name>generated-bucket</Name>
                <Prefix>Chosen%2F</Prefix><Delimiter>%2F</Delimiter><EncodingType>url</EncodingType>
                <IsTruncated>false</IsTruncated></ListBucketResult>
                """.utf8), [:])
        })
        func target(_ allow: Bool) throws -> S3BucketTarget {
            try .init(endpoint: "https://0123456789abcdef0123456789abcdef.r2.cloudflarestorage.com",
                bucket: "generated-bucket", prefix: "Chosen", region: "", service: .cloudflare,
                allowingCloudflareNewFiles: allow)
        }
        let writable = try await session.connect(to: target(true), using: key)
        await #expect(throws: S3Failure.invalidUploadGroup) {
            try await session.uploadLocalFiles([a, b], in: writable, excluding: [], history: history,
                confirming: { true }, reporting: { _, _ in })
        }
        await #expect(throws: S3Failure.invalidUploadGroup) {
            try await session.uploadLocalFiles([a, a], in: writable, excluding: [], history: history,
                confirming: { true }, reporting: { _, _ in })
        }
        #expect(try await session.pendingUploads(in: writable, history: history).isEmpty)
        await session.disconnect()
        let readOnly = try await session.connect(to: target(false), using: key)
        await #expect(throws: S3Failure.uploadUnavailable) {
            try await session.uploadLocalFiles([a, b], in: readOnly, excluding: [], history: history,
                confirming: { true }, reporting: { _, _ in })
        }
    }

    @MainActor @Test func cloudflarePaneCopyUsesOneConditionalNewKeyWrite() async throws {
        let area = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: area) }
        let wire = R2PaneCopyWire()
        let target = try S3BucketTarget(endpoint: "https://0123456789abcdef0123456789abcdef.r2.cloudflarestorage.com",
            bucket: "generated-bucket", prefix: "Chosen", region: "", service: .cloudflare, allowingCloudflareNewFiles: true)
        let key = try S3AccessKey(id: "generated-key", secret: "generated-secret", sessionToken: "")
        let source = S3BucketSession(allowingCloudflareNewFiles: true, generatedRequest: { try await wire.send($0, limit: $1) })
        let targetSession = S3BucketSession(allowingCloudflareNewFiles: true, generatedRequest: { try await wire.send($0, limit: $1) })
        let start = try await source.connect(to: target, using: key)
        let other = try await targetSession.connect(to: target, using: key)
        let targetFolder = try #require(other.items.first(where: { $0.isFolder })?.folder)
        let destination = try await targetSession.list(targetFolder)
        let selected = try #require(start.items.first(where: { !$0.isFolder }))
        let offer = try await source.bucketCopySource(selected, in: start)
        let history = S3UploadHistory(stateDirectory: area)
        #expect(start.folder.service == .cloudflare && destination.folder.service == .cloudflare)
        #expect(destination.canReceiveCopy(from: start) && !other.canReceiveCopy(from: start))
        await #expect(throws: S3Failure.changed) {
            try await targetSession.copyWithinBucket(offer, named: "Copy.txt", in: destination, history: history) { false }
        }
        #expect(await wire.puts == 0)
        #expect(try await targetSession.copyWithinBucket(offer, named: "Copy.txt", in: destination, history: history) { true } == .created)
        #expect(await wire.puts == 1)
        let refreshed = try await source.list(start.folder)
        #expect(!refreshed.items.isEmpty)
        await #expect(throws: S3Failure.changed) {
            try await targetSession.copyWithinBucket(offer, named: "Elsewhere.txt", in: destination, history: history) { true }
        }
        #expect(await wire.puts == 1)
        #expect(try await targetSession.pendingUploads(in: destination, history: history).isEmpty)
        let vault = S3SavedConnection(backend: GeneratedLoginKeychain(), provider: .cloudflare)
        let work = try await source.rememberConnection(refreshed, in: vault, nickname: "Work")
        let reports = try await source.rememberConnection(refreshed, in: vault, nickname: "Reports")
        let archive = try await source.rememberConnection(refreshed, in: vault, nickname: "Archive")
        #expect(Set(try await vault.savedShortcuts().map(\.id)) == [work.id, reports.id, archive.id])
        let renamed = try await vault.rename(reports, to: "Team Reports")
        #expect(renamed.id == reports.id && renamed.nickname == "Team Reports")
        await #expect(throws: S3Failure.uploadUnavailable) {
            try await S3BucketSession(allowingServerChanges: false).connectSaved(renamed, from: vault)
        }
        await source.disconnect()
        #expect(try await source.connectSaved(renamed, from: vault).canUpload)
        try await vault.forget(matching: renamed)
        #expect(try await vault.savedShortcuts().count == 2)
    }

    private actor R2PaneCopyWire {
        private let source = Data(repeating: 0x52, count: 8 << 20)
        private let tag = "\"source-etag\""
        private let copyTag = "\"copy-etag\""
        private var marker: String?
        private(set) var puts = 0

        func send(_ request: URLRequest, limit: Int) throws -> (Int, Data, [String: String]) {
            let url = try #require(request.url)
            let method = try #require(request.httpMethod)
            let root = "/generated-bucket"
            if method == "GET", url.path == root {
                let fields = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
                let prefix = try #require(fields?.first(where: { $0.name == "prefix" })?.value)
                let base = prefix == "Chosen/"
                #expect(base || prefix == "Chosen/Other/")
                let grouped = fields?.contains(where: { $0.name == "delimiter" }) == true
                let rows = base ? "<Contents><Key>Chosen%2FOriginal.txt</Key><Size>\(source.count)</Size><ETag>\(tag)</ETag></Contents>" : ""
                let children = base && grouped && fields?.first(where: { $0.name == "max-keys" })?.value != "1"
                    ? "<CommonPrefixes><Prefix>Chosen%2FOther%2F</Prefix></CommonPrefixes>" : ""
                let xml = """
                    <ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Name>generated-bucket</Name>
                    <Prefix>\(prefix.replacingOccurrences(of: "/", with: "%2F"))</Prefix>\(grouped ? "<Delimiter>%2F</Delimiter>" : "")
                    <EncodingType>url</EncodingType><IsTruncated>false</IsTruncated>\(rows)\(children)</ListBucketResult>
                    """
                return (200, Data(xml.utf8), [:])
            }
            if url.path == root + "/Chosen/Original.txt", method == "HEAD" || method == "GET" {
                #expect(request.value(forHTTPHeaderField: "If-Match") == tag)
                return (200, method == "GET" ? source : Data(), ["ETag": tag, "Content-Length": String(source.count)])
            }
            guard url.path == root + "/Chosen/Other/Copy.txt" else { throw S3Failure.unexpectedReply }
            if method == "PUT" {
                #expect(limit == 0 && request.httpBody == source && request.value(forHTTPHeaderField: "If-None-Match") == "*")
                #expect(request.value(forHTTPHeaderField: "Content-MD5") != nil
                    && request.value(forHTTPHeaderField: "X-Amz-Copy-Source") == nil)
                guard let receipt = request.value(forHTTPHeaderField: S3UploadIntent.markerHeader) else { throw S3Failure.unexpectedReply }
                marker = receipt
                puts += 1
                return (200, Data(), ["ETag": copyTag])
            }
            let publication = try #require(marker)
            #expect(method == "HEAD" || method == "GET")
            return (200, method == "GET" ? source : Data(), ["ETag": copyTag, "Content-Length": String(source.count),
                S3UploadIntent.markerHeader: publication])
        }
    }

    private actor EmptyCreateWire {
        static let cloudflareHost = "0123456789abcdef0123456789abcdef.r2.cloudflarestorage.com"
        let mode: EmptyCreate
        let kind: S3EmptyItemKind
        let key: String
        let cloudflare: Bool
        private(set) var marker: String?
        private var hidesChild = false
        private(set) var calls: [String] = []

        init(mode: EmptyCreate, kind: S3EmptyItemKind, name: String, cloudflare: Bool = false) {
            self.mode = mode
            self.kind = kind
            self.cloudflare = cloudflare
            key = "Chosen+Folder/" + name + (kind == .folder ? "/" : "")
        }

        func hideChild(_ value: Bool) { hidesChild = value }

        func send(_ request: URLRequest, limit: Int) throws -> (Int, Data, [String: String]) {
            let route = try #require(request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) })
            #expect(route.host == (cloudflare ? Self.cloudflareHost : "s3.us-east-1.amazonaws.com"))
            let owner = mode == .readOnly || cloudflare ? nil : "000000000001"
            #expect(request.value(forHTTPHeaderField: "x-amz-expected-bucket-owner") == owner)
            let markerRow = "<Contents><Key>\(S3SignatureV4.encode(key))</Key><ETag>\(tag)</ETag><Size>0</Size></Contents>"
            if route.percentEncodedPath == "/generated-bucket" {
                let query = route.queryItems ?? []
                let offered = try #require(query.first(where: { $0.name == "prefix" })?.value)
                let grouped = query.contains(.init(name: "delimiter", value: "/"))
                let rows: String
                if offered == "Chosen+Folder/" && grouped {
                    calls.append("LIST")
                    rows = marker == nil ? "" : kind == .folder
                        ? "<CommonPrefixes><Prefix>\(S3SignatureV4.encode(key))</Prefix></CommonPrefixes>" : markerRow
                } else {
                    #expect(kind == .folder && offered == key)
                    calls.append(grouped ? "CHILD" : "PREFIX")
                    let adjacent = mode == .occupiedChild || mode == .lateChild && marker != nil
                    let other = adjacent ? "<Contents><Key>\(S3SignatureV4.encode(key + "Other.txt"))</Key><ETag>\(tag)</ETag><Size>5</Size></Contents>" : ""
                    rows = (marker == nil || hidesChild ? "" : markerRow) + other
                }
                return (200, Data(S3BucketTests.xml(prefix: S3SignatureV4.encode(offered), elements: rows,
                    continuation: nil, grouped: grouped).utf8), [:])
            }
            let method = try #require(request.httpMethod)
            calls.append(method)
            #expect(route.percentEncodedPath == "/generated-bucket/" + S3SignatureV4.encode(key, keepingSlashes: true))
            #expect(route.query == nil && limit == 0)
            let digest = Data(SHA256.hash(data: Data())).base64EncodedString()
            if method == "PUT" {
                #expect(marker == nil && request.httpBody?.isEmpty == true)
                #expect(request.value(forHTTPHeaderField: "If-None-Match") == "*")
                let signed = try #require(request.value(forHTTPHeaderField: "Authorization"))
                #expect(signed.contains("if-none-match"))
                #expect(request.value(forHTTPHeaderField: "x-amz-checksum-sha256") == (cloudflare ? nil : digest))
                if cloudflare {
                    #expect(signed.contains("/auto/s3/aws4_request") && signed.contains("content-md5"))
                    #expect(request.value(forHTTPHeaderField: "Content-MD5") == Data(Insecure.MD5.hash(data: Data())).base64EncodedString())
                }
                #expect(request.value(forHTTPHeaderField: "Content-Type") == (kind == .folder ? "application/octet-stream" : "text/plain;charset=utf-8"))
                let offered = try #require(request.value(forHTTPHeaderField: S3UploadIntent.markerHeader))
                #expect(UUID(uuidString: offered) != nil)
                if mode == .lateMarker {
                    marker = "other-writer"
                    return (412, Data(), [:])
                }
                marker = offered
                let headers = cloudflare ? ["ETag": tag] : ["ETag": tag, "x-amz-checksum-sha256": digest, "x-amz-version-id": "v-empty"]
                return (mode == .lostReply ? 503 : 200, Data(), headers)
            }
            #expect(method == "GET" || method == "HEAD")
            let publication = try #require(marker)
            var headers = ["ETag": tag, "Content-Length": "0", S3UploadIntent.markerHeader: publication]
            if !cloudflare { headers["x-amz-version-id"] = "v-empty" }
            return (200, Data(), headers)
        }

        private var tag: String { "\"e-empty\"" }
    }

    @Test func versionHistoryChecksTwoPagesAndExactBodyBeforeComparisonAndLocalPublication() async throws {
        let wire = VersionsFixture()
        let session = S3BucketSession(allowingServerChanges: false, generatedRequest: { try await wire.send($0, limit: $1) })
        let target = try S3BucketTarget(endpoint: "", bucket: "generated-bucket", prefix: "Chosen+Folder",
            region: "us-east-1", service: .amazon)
        let key = try S3AccessKey(id: "generated-key", secret: "generated-secret", sessionToken: "")
        let page = try await session.connect(to: target, using: key)
        let item = try #require(page.items.first)
        let history = try await session.versionHistory(for: item, in: page)
        #expect(history.entries.count == 2 && !history.isIncomplete && history.glacierArchiveCount == 1)
        let earlier = try #require(history.entries.first(where: { $0.canReadText }))
        let archived = try #require(history.entries.first(where: { !$0.canDownload }))
        #expect(earlier.storageClass == .standard && archived.storageClass == .glacierFlexibleRetrieval)
        #expect(await wire.versionLists == 2)
        #expect(await wire.versionBodies == 0)
        await #expect(throws: S3Failure.unsupportedObject) { try await session.readTextVersion(archived.id, from: history, in: page) }
        let pair = try await session.compareTextVersion(earlier.id, from: history, in: page)
        #expect(pair.left.encoded == VersionsFixture.earlier && pair.right.encoded == Self.bytes)

        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = root.appendingPathComponent("history")
        let engine = RecoverableFileOperations(journalDirectory: journal, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let occupied = root.appendingPathComponent("Occupied.txt")
        try Self.bytes.write(to: occupied, options: .withoutOverwriting)
        await #expect(throws: FileOperationFailure.conflict) {
            try await session.prepareVersionDownload(earlier.id, from: history, in: page, to: occupied,
                using: engine, chosenCloudRoots: [], retaining: true)
        }
        #expect(await wire.versionBodies == 1)
        let destination = root.appendingPathComponent("Earlier.txt")
        let plan = try await session.prepareVersionDownload(earlier.id, from: history, in: page, to: destination,
            using: engine, chosenCloudRoots: [], retaining: true)
        let saved = await engine.performReceivedFile(plan)
        #expect(saved.result.disposition == .succeeded)
        #expect(try Data(contentsOf: destination) == VersionsFixture.earlier)
        #expect(try destination.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil)
        let cold = RecoverableFileOperations(journalDirectory: journal, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        #expect(await cold.undo(recordID: try #require(saved.recordID)).result.disposition == .succeeded)
        #expect(!FileManager.default.fileExists(atPath: destination.path))
        #expect(try Data(contentsOf: occupied) == Self.bytes)
        #expect(await wire.versionBodies == 2)
    }

    @Test func versionHistoryRefusesMatchedTagsWithChangedCurrentOrHistoricalVersionIDs() async throws {
        let wire = VersionsFixture()
        let session = S3BucketSession(generatedRequest: { try await wire.send($0, limit: $1) })
        let target = try S3BucketTarget(endpoint: "", bucket: "generated-bucket", prefix: "Chosen+Folder",
            region: "us-east-1", service: .amazon)
        let key = try S3AccessKey(id: "generated-key", secret: "generated-secret", sessionToken: "")
        let page = try await session.connect(to: target, using: key)
        let item = try #require(page.items.first)
        let history = try await session.versionHistory(for: item, in: page)
        let earlier = try #require(history.entries.first(where: { $0.canReadText }))
        await wire.changeHistoricalID()
        await #expect(throws: S3Failure.changed) { try await session.readTextVersion(earlier.id, from: history, in: page) }
        await wire.changeCurrentID()
        await #expect(throws: S3Failure.changed) { try await session.versionHistory(for: item, in: page) }
        await #expect(throws: S3Failure.changed) { try await session.readTextVersion(earlier.id, from: history, in: page) }
        #expect(await wire.versionBodies == 0)
        let next = try await session.list(page.folder)
        await #expect(throws: S3Failure.changed) { try await session.readTextVersion(earlier.id, from: history, in: next) }
    }
    #endif

    enum DeletedObjectRead: CaseIterable, Sendable { case stable, splitVersionPages, changedBeforeBody, changedAfterBody }

    #if DEBUG
    @Test(arguments: DeletedObjectRead.allCases)
    func deletedObjectsDownloadOnlyTheCheckedEarlierVersion(_ mode: DeletedObjectRead) async throws {
        let wire = DeletedObjectsFixture(mode)
        let session = S3BucketSession(allowingServerChanges: false, generatedRequest: { try await wire.send($0, limit: $1) })
        let target = try S3BucketTarget(endpoint: "", bucket: "generated-bucket", prefix: "Chosen+Folder",
            region: "us-east-1", service: .amazon)
        let key = try S3AccessKey(id: "generated-key", secret: "generated-secret", sessionToken: "")
        let page = try await session.connect(to: target, using: key)
        #expect(page.items.isEmpty && page.canReviewDeletedObjects)
        let report = try await session.deletedObjects(in: page)
        #expect(!report.isIncomplete && report.items.count == 3)
        let file = try #require(report.items.first { $0.name == "Lost+Note.txt" })
        #expect(file.canDownloadCopy && file.previousByteCount == Int64(Self.bytes.count))
        #expect(report.items.first { $0.name == "Archived.txt" }?.canDownloadCopy == false)
        #expect(report.items.first { $0.name == "OnlyMarker.txt" }?.canDownloadCopy == false)
        #expect(await wire.bodyRequests == 0)
        #expect(await wire.versionLists == (mode == .splitVersionPages ? 2 : 1))

        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = root.appendingPathComponent("history")
        let engine = RecoverableFileOperations(journalDirectory: journal, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let destination = root.appendingPathComponent("Recovered Note.txt")
        if mode == .stable || mode == .splitVersionPages {
            let occupied = root.appendingPathComponent("Occupied.txt")
            try Data([4]).write(to: occupied, options: .withoutOverwriting)
            await #expect(throws: FileOperationFailure.conflict) {
                try await session.prepareDeletedObjectDownload(file.id, from: report, in: page, to: occupied,
                    using: engine, chosenCloudRoots: [], retaining: true)
            }
            #expect(await wire.bodyRequests == 0)
            let plan = try await session.prepareDeletedObjectDownload(file.id, from: report, in: page, to: destination,
                using: engine, chosenCloudRoots: [], retaining: true)
            let saved = await engine.performReceivedFile(plan)
            #expect(saved.result.disposition == .succeeded)
            #expect(try Data(contentsOf: destination) == Self.bytes)
            #expect(try destination.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil)
            let cold = RecoverableFileOperations(journalDirectory: journal, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
            #expect(await cold.undo(recordID: try #require(saved.recordID)).result.disposition == .succeeded)
            #expect(try Data(contentsOf: occupied) == Data([4]))
            let refreshed = try await session.list(page.folder)
            await #expect(throws: S3Failure.changed) {
                try await session.prepareDeletedObjectDownload(file.id, from: report, in: refreshed, to: destination,
                    using: engine, chosenCloudRoots: [], retaining: true)
            }
        } else {
            await #expect(throws: S3Failure.changed) {
                try await session.prepareDeletedObjectDownload(file.id, from: report, in: page, to: destination,
                    using: engine, chosenCloudRoots: [], retaining: true)
            }
        }
        #expect(!FileManager.default.fileExists(atPath: destination.path))
        #expect(await wire.bodyRequests == (mode == .changedBeforeBody ? 0 : 1))
        let expectedLists = switch mode {
        case .changedBeforeBody: 2
        case .splitVersionPages: 6
        default: 3
        }
        #expect(await wire.versionLists == expectedLists)
    }
    #endif

    @Test func deletedObjectsRejectWrongPrefixDelimiterAndDuplicateLatest() throws {
        let original = DeletedObjectsFixture.report()
        for changed in [original.replacingOccurrences(of: "<Prefix>Chosen%2BFolder%2F", with: "<Prefix>Unrelated%2F"),
                        original.replacingOccurrences(of: "<Delimiter>%2F", with: "<Delimiter>%3A"),
                        original.replacingOccurrences(of: "<IsLatest>false", with: "<IsLatest>true"),
                        original.replacingOccurrences(of: "Chosen%2BFolder%2FLost%2B", with: "Unrelated%2FLost%2B")] {
            #expect(throws: S3Failure.unexpectedReply) {
                let prefix = "Chosen+Folder/"
                let page = try S3DeletedObjectListing.decodePage(Data(changed.utf8), bucket: "generated-bucket", prefix: prefix, after: nil)
                return try S3DeletedObjectListing.combine([page], prefix: prefix)
            }
        }
    }

    enum DeletedObjectCopy: CaseIterable, Sendable { case created, occupied, changedBeforeWrite, lostReply, stopped, readOnly }

    #if DEBUG
    enum LargeDeletedDownload: CaseIterable, Sendable { case saved, markerChanged, noPrivateStorage }

    @Test(arguments: LargeDeletedDownload.allCases)
    func deletedObjectsStreamLargerCheckedVersions(_ mode: LargeDeletedDownload) async throws {
        let payload = Data(repeating: 51, count: CloudDownloadProducer.maximumBufferedBytes + 3)
        let wire = DeletedObjectsFixture(mode == .markerChanged ? .changedAfterBody : .stable, payload: payload)
        let session = S3BucketSession(allowingServerChanges: false, generatedRequest: { try await wire.send($0, limit: $1) })
        let target = try S3BucketTarget(endpoint: "", bucket: "generated-bucket", prefix: "Chosen+Folder", region: "us-east-1", service: .amazon)
        let key = try S3AccessKey(id: "generated-key", secret: "generated-secret", sessionToken: "")
        let page = try await session.connect(to: target, using: key)
        let report = try await session.deletedObjects(in: page)
        let row = try #require(report.items.first { $0.name == "Lost+Note.txt" })
        #expect(row.requiresDownloadStaging && row.canDownloadCopy && !row.canSaveNewCopy && row.previousByteCount == Int64(payload.count))
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let state = root.appendingPathComponent("Private State", isDirectory: true)
        let journal = root.appendingPathComponent("History", isDirectory: true)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let engine = RecoverableFileOperations(journalDirectory: journal, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let targetURL = root.appendingPathComponent("Restored.txt")
        func prepare(staging: URL?) async throws -> ReceivedFilePlan {
            try await session.prepareDeletedObjectDownload(row.id, from: report, in: page, to: targetURL, using: engine,
                chosenCloudRoots: [], retaining: true, stagingIn: staging, receivedBytes: {
                    await wire.recordProgress($0, total: $1)
                })
        }
        if mode == .noPrivateStorage {
            await #expect(throws: S3Failure.downloadStagingUnavailable) { try await prepare(staging: nil) }
            #expect(await wire.bodyRequests == 0)
        } else if mode == .markerChanged {
            await #expect(throws: S3Failure.changed) { try await prepare(staging: state) }
            #expect(await wire.bodyRequests == 1)
        } else {
            let plan = try await prepare(staging: state)
            let saved = await engine.performReceivedFile(plan)
            #expect(saved.result.disposition == .succeeded)
            #expect(try Data(contentsOf: targetURL) == payload)
            #expect(try targetURL.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil)
            let cold = RecoverableFileOperations(journalDirectory: journal, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
            #expect(await cold.undo(recordID: try #require(saved.recordID)).result.disposition == .succeeded)
            #expect(await wire.bodyRequests == 1)
        }
        #expect(!FileManager.default.fileExists(atPath: targetURL.path))
        #expect(await wire.finalProgress == (mode == .noPrivateStorage ? 0 : payload.count))
    }

    @Test(arguments: DeletedObjectCopy.allCases)
    func deletedObjectsCopyCheckedBytesToANewKey(_ mode: DeletedObjectCopy) async throws {
        let wire = DeletedObjectsFixture(.stable, copying: mode)
        let session = S3BucketSession(allowingServerChanges: mode != .readOnly, generatedRequest: { try await wire.send($0, limit: $1) })
        let target = try S3BucketTarget(endpoint: "", bucket: "generated-bucket", prefix: "Chosen+Folder",
            region: "us-east-1", expectedBucketOwner: mode == .readOnly ? nil : "123456789012", service: .amazon)
        let key = try S3AccessKey(id: "generated-key", secret: "generated-secret", sessionToken: "")
        let page = try await session.connect(to: target, using: key)
        let report = try await session.deletedObjects(in: page)
        let entry = try #require(report.items.first(where: { $0.canSaveNewCopy }))
        #expect(!report.isIncomplete && report.items.filter(\.canSaveNewCopy).map(\.name) == ["Lost+Note.txt"])
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let history = S3UploadHistory(stateDirectory: root)
        let name = "Recovered.txt"
        if mode == .readOnly {
            await #expect(throws: S3Failure.uploadUnavailable) {
                try await session.copyDeletedObject(entry.id, from: report, named: name, in: page, history: history) { true }
            }
        } else {
            await #expect(throws: S3Failure.invalidUploadName) {
                try await session.copyDeletedObject(entry.id, from: report, named: "LOST+NOTE.TXT", in: page, history: history) { true }
            }
            switch mode {
            case .created, .occupied, .lostReply:
                let outcome: S3UploadOutcome = mode == .created ? .created : mode == .occupied ? .nameInUse : .needsReview
                #expect(try await session.copyDeletedObject(entry.id, from: report, named: name, in: page, history: history) { true } == outcome)
            case .changedBeforeWrite, .stopped:
                await #expect(throws: S3Failure.changed) {
                    try await session.copyDeletedObject(entry.id, from: report, named: name, in: page, history: history) { mode != .stopped }
                }
            case .readOnly: break
            }
        }
        let copies = await wire.copyWrites, body = await wire.bodyRequests, readback = await wire.copyReadbacks
        #expect(copies == ([.created, .occupied, .lostReply].contains(mode) ? 1 : 0))
        #expect(body == ([.stopped, .readOnly].contains(mode) ? 0 : 1))
        #expect(readback == (mode == .created ? 1 : 0))
        if mode != .readOnly {
            let cold = S3UploadHistory(stateDirectory: root)
            let pending = try await session.pendingUploads(in: page, history: cold)
            #expect(pending.map(\.name) == (mode == .lostReply ? [name] : []))
            if mode == .lostReply {
                #expect(try await session.checkUpload(try #require(pending.first), in: page, history: cold) == .matchingObject)
                let finalWrites = await wire.copyWrites, checkedReads = await wire.copyReadbacks
                #expect(finalWrites == 1 && checkedReads == 1)
            }
        }
    }
    #endif

    @Test func deletedObjectsRejectUnboundAndNonadvancingPageMarkers() throws {
        let prefix = "Chosen+Folder/"
        let bucket = "generated-bucket"
        let first = DeletedObjectsFixture.splitStart(prefix: "Chosen%2BFolder%2F", grouped: true)
        let page = try S3DeletedObjectListing.decodePage(Data(first.utf8), bucket: bucket, prefix: prefix, after: nil)
        let cursor = try #require(page.next)
        let continuation = DeletedObjectsFixture.splitContinuation(prefix: "Chosen%2BFolder%2F", grouped: true)
        let repeated = continuation.replacingOccurrences(of: "<IsTruncated>false</IsTruncated>", with: """
            <IsTruncated>true</IsTruncated><NextKeyMarker>Chosen%2BFolder%2FLost%2BNote.txt</NextKeyMarker>
            <NextVersionIdMarker>selected+marker/=</NextVersionIdMarker>
            """)
        let wrongKey = continuation.replacingOccurrences(of: "<KeyMarker>Chosen%2BFolder%2F", with: "<KeyMarker>Other%2F")
        let wrongVersion = continuation.replacingOccurrences(of: "<VersionIdMarker>selected", with: "<VersionIdMarker>unknown")
        for malformed in [repeated, wrongKey, wrongVersion] {
            #expect(throws: S3Failure.unexpectedReply) {
                try S3DeletedObjectListing.decodePage(Data(malformed.utf8), bucket: bucket, prefix: prefix, after: cursor)
            }
        }
        let unsafe = first.replacingOccurrences(of: "<NextKeyMarker>Chosen%2BFolder%2F", with: "<NextKeyMarker>Other%2F")
        #expect(throws: S3Failure.unexpectedReply) {
            try S3DeletedObjectListing.decodePage(Data(unsafe.utf8), bucket: bucket, prefix: prefix, after: nil)
        }
        let partial = try S3DeletedObjectListing.combine([page], prefix: prefix)
        #expect(partial.isIncomplete && partial.rows.first(where: { $0.name == "Lost+Note.txt" })?.earlier == nil)
    }

    private actor DeletedObjectsFixture {
        private static let prefix = "Chosen%2BFolder%2F"
        private static let encodedKey = prefix + "Lost%2BNote.txt"
        private static let tag = "\"generated-deleted-content\""
        private static let version = "prior+/="
        private static let cursorVersion = "selected+marker/="
        private static let copyTag = "\"generated-new-object\""
        private let mode: DeletedObjectRead
        private let copying: DeletedObjectCopy?
        private let payload: Data
        private(set) var versionLists = 0
        private(set) var bodyRequests = 0
        private(set) var copyWrites = 0
        private(set) var copyReadbacks = 0
        private var copyMarker: String?
        private(set) var finalProgress = 0

        init(_ mode: DeletedObjectRead, copying: DeletedObjectCopy? = nil, payload: Data = S3BucketTests.bytes) {
            self.mode = mode; self.copying = copying; self.payload = payload
        }

        func recordProgress(_ received: Int, total: Int) {
            #expect(total == payload.count && received > finalProgress && received <= total)
            finalProgress = received
        }

        func send(_ request: URLRequest, limit: Int) throws -> (Int, Data, [String: String]) {
            let parts = try #require(request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) })
            let query = Dictionary(uniqueKeysWithValues: (parts.queryItems ?? []).map { ($0.name, $0.value ?? "") })
            if let copying, parts.path == "/generated-bucket/Chosen+Folder/Recovered.txt" {
                #expect(query.isEmpty && request.value(forHTTPHeaderField: "x-amz-expected-bucket-owner") == "123456789012")
                let header = "x-amz-meta-traverse-publication"
                if request.httpMethod == "PUT" {
                    copyWrites += 1
                    #expect(limit == 0 && request.httpBody == S3BucketTests.bytes)
                    #expect(request.value(forHTTPHeaderField: "If-None-Match") == "*")
                    #expect(request.value(forHTTPHeaderField: "x-amz-copy-source") == nil)
                    let submitted = try #require(request.value(forHTTPHeaderField: header))
                    #expect(UUID(uuidString: submitted) != nil)
                    if copying == .occupied { return (412, Data(), [:]) }
                    copyMarker = submitted
                    if copying == .lostReply { throw S3Failure.unavailable }
                    return (200, Data(), ["ETag": Self.copyTag, "x-amz-version-id": "created-copy"])
                }
                if copying == .occupied {
                    #expect(request.httpMethod == "HEAD" && request.httpBody == nil && limit == 0)
                    return (200, Data(), ["ETag": "\"different-object\"", "Content-Length": "1", "x-amz-version-id": "different"])
                }
                let marker = try #require(copyMarker)
                let condition = request.value(forHTTPHeaderField: "If-Match")
                #expect(request.httpBody == nil && (condition == Self.copyTag || copying == .lostReply && request.httpMethod == "HEAD" && condition == nil))
                let headers = ["ETag": Self.copyTag, "Content-Length": String(S3BucketTests.bytes.count),
                    "x-amz-version-id": "created-copy", header: marker]
                if request.httpMethod == "HEAD", limit == 0 { return (200, Data(), headers) }
                #expect(request.httpMethod == "GET" && limit == S3BucketTests.bytes.count)
                copyReadbacks += 1
                return (200, S3BucketTests.bytes, headers)
            }
            #expect(request.httpBody == nil)
            #expect(parts.scheme == "https" && parts.host == "s3.us-east-1.amazonaws.com")
            if parts.path == "/generated-bucket" {
                #expect(request.httpMethod == "GET")
                #expect(limit == S3Listing.maximumBytes)
                if query["list-type"] == "2" {
                    #expect(query["prefix"] == "Chosen+Folder/" && query["delimiter"] == "/")
                    return (200, Data(S3BucketTests.xml(prefix: Self.prefix, elements: "", continuation: nil).utf8), [:])
                }
                #expect(query["versions"] == "" && query["encoding-type"] == "url" && query["max-keys"] == "100")
                versionLists += 1
                if query["delimiter"] == "/" {
                    if mode == .splitVersionPages, query["key-marker"] != nil {
                        #expect(query.count == 7 && query["prefix"] == "Chosen+Folder/")
                        #expect(query["key-marker"] == "Chosen+Folder/Lost+Note.txt" && query["version-id-marker"] == Self.cursorVersion)
                        #expect(parts.percentEncodedQuery?.contains("version-id-marker=selected%2Bmarker%2F%3D") == true)
                        return (200, Data(Self.splitContinuation(prefix: Self.prefix, grouped: true).utf8), [:])
                    }
                    #expect(query.count == 5 && query["prefix"] == "Chosen+Folder/")
                    if mode == .splitVersionPages { return (200, Data(Self.splitStart(prefix: Self.prefix, grouped: true).utf8), [:]) }
                    return (200, Data(Self.report(size: payload.count).utf8), [:])
                }
                if mode == .splitVersionPages, query["key-marker"] != nil {
                    #expect(query.count == 6 && query["prefix"] == "Chosen+Folder/Lost+Note.txt")
                    #expect(query["key-marker"] == query["prefix"] && query["version-id-marker"] == Self.cursorVersion)
                    return (200, Data(Self.splitContinuation(prefix: Self.encodedKey, grouped: false).utf8), [:])
                }
                #expect(query.count == 4 && query["prefix"] == "Chosen+Folder/Lost+Note.txt")
                if mode == .splitVersionPages { return (200, Data(Self.splitStart(prefix: Self.encodedKey, grouped: false).utf8), [:]) }
                let changed = mode == .changedBeforeBody || mode == .changedAfterBody && bodyRequests > 0
                    || copying == .changedBeforeWrite && versionLists >= 4
                let marker = Self.deleteMarker(Self.encodedKey, version: changed ? "new-delete-marker" : "selected-delete-marker")
                let listing = Self.listing(prefix: Self.encodedKey, delimiter: false, rows: marker + Self.versionRow(Self.encodedKey, size: payload.count))
                return (200, Data(listing.utf8), [:])
            }
            #expect(parts.percentEncodedPath == "/generated-bucket/" + Self.encodedKey.replacingOccurrences(of: "%2F", with: "/"))
            #expect(parts.percentEncodedQuery == "versionId=prior%2B%2F%3D")
            #expect(request.value(forHTTPHeaderField: "If-Match") == Self.tag)
            #expect(request.value(forHTTPHeaderField: "Accept-Encoding") == "identity")
            let headers = ["ETag": Self.tag, "Content-Length": String(payload.count), "x-amz-version-id": Self.version]
            if request.httpMethod == "HEAD", limit == 0 { return (200, Data(), headers) }
            #expect(request.httpMethod == "GET" && limit == payload.count)
            bodyRequests += 1
            return (200, payload, headers)
        }

        static func report(size: Int = S3BucketTests.bytes.count) -> String {
            let archived = prefix + "Archived.txt", onlyMarker = prefix + "OnlyMarker.txt", live = prefix + "Live.txt"
            return listing(prefix: prefix, delimiter: true,
                rows: deleteMarker(encodedKey) + versionRow(encodedKey, size: size) + deleteMarker(archived)
                    + versionRow(archived, storage: "GLACIER") + deleteMarker(onlyMarker)
                    + versionRow(live, latest: true) + deleteMarker(live, latest: false))
        }

        static func splitStart(prefix: String, grouped: Bool) -> String {
            let archived = Self.prefix + "Archived.txt"
            let rows = (grouped ? deleteMarker(archived) + versionRow(archived, storage: "GLACIER") : "")
                + deleteMarker(encodedKey, version: cursorVersion)
            let cursor = "<NextKeyMarker>\(encodedKey)</NextKeyMarker><NextVersionIdMarker>\(cursorVersion)</NextVersionIdMarker>"
            return listing(prefix: prefix, delimiter: grouped, rows: rows, incomplete: true, markers: cursor)
        }

        static func splitContinuation(prefix: String, grouped: Bool) -> String {
            let rows = versionRow(encodedKey) + (grouped ? deleteMarker(Self.prefix + "OnlyMarker.txt") : "")
            let echo = "<KeyMarker>\(encodedKey)</KeyMarker><VersionIdMarker>\(cursorVersion)</VersionIdMarker>"
            return listing(prefix: prefix, delimiter: grouped, rows: rows, markers: echo)
        }

        private static func versionRow(_ key: String, latest: Bool = false, storage: String = "STANDARD", size: Int = S3BucketTests.bytes.count) -> String {
            "<Version><Key>\(key)</Key><VersionId>\(version)</VersionId><IsLatest>\(latest)</IsLatest><LastModified>2026-11-20T10:00:00Z</LastModified><Size>\(size)</Size><ETag>\(tag)</ETag><StorageClass>\(storage)</StorageClass></Version>"
        }

        private static func deleteMarker(_ key: String, version: String = "selected-delete-marker", latest: Bool = true) -> String {
            "<DeleteMarker><Key>\(key)</Key><VersionId>\(version)</VersionId><IsLatest>\(latest)</IsLatest><LastModified>2026-11-20T11:00:00Z</LastModified></DeleteMarker>"
        }

        private static func listing(prefix: String, delimiter: Bool, rows: String, incomplete: Bool = false, markers: String = "") -> String {
            let separator = delimiter ? "<Delimiter>%2F</Delimiter>" : ""
            return """
            <ListVersionsResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Name>generated-bucket</Name>
            <Prefix>\(prefix)</Prefix>\(separator)<EncodingType>url</EncodingType><IsTruncated>\(incomplete)</IsTruncated>
            \(markers)\(rows)</ListVersionsResult>
            """
        }
    }

    #if DEBUG
    @Test(arguments: [true, false])
    func amazonCopySourcePreservesItsBoundVersionBeforeAndAfterReading(stable: Bool) async throws {
        let wire = VersionsFixture()
        let session = S3BucketSession(allowingServerChanges: false, generatedRequest: { try await wire.send($0, limit: $1) })
        let target = try S3BucketTarget(endpoint: "", bucket: "generated-bucket", prefix: "Chosen+Folder",
            region: "us-east-1", service: .amazon)
        let key = try S3AccessKey(id: "generated-key", secret: "generated-secret", sessionToken: "")
        let page = try await session.connect(to: target, using: key)
        let row = try #require(page.items.first)
        #expect(row.canCopyToNextcloud && !page.canUpload)
        let source = try await session.nextcloudCopySource(row, in: page)
        #expect(await wire.objectBodies == 0)
        if stable {
            #expect(try await source.read() == Self.bytes)
            try await source.revalidate()
            #expect(await wire.objectBodies == 1)
            await wire.changeCurrentID()
            await #expect(throws: S3Failure.changed) { try await source.revalidate() }
        } else {
            await wire.changeCurrentID()
            await #expect(throws: S3Failure.changed) { try await source.read() }
            #expect(await wire.objectBodies == 0)
        }
        await session.disconnect()
    }

    enum LargeDownload: CaseIterable, Sendable { case current, earlier, changed, truncated }

    @Test(arguments: LargeDownload.allCases)
    func amazonLargeDownloadUsesPrivateStageAndExactVersion(_ mode: LargeDownload) async throws {
        let payload = Data(repeating: 0x53, count: (16 << 20) + 123)
        let wire = VersionsFixture(current: mode == .earlier ? Self.bytes : payload, earlier: payload, largeMode: mode)
        let session = S3BucketSession(allowingServerChanges: false, generatedRequest: { try await wire.send($0, limit: $1) })
        let target = try S3BucketTarget(endpoint: "", bucket: "generated-bucket", prefix: "Chosen+Folder",
            region: "us-east-1", service: .amazon)
        let key = try S3AccessKey(id: "generated-key", secret: "generated-secret", sessionToken: "")
        let page = try await session.connect(to: target, using: key)
        let row = try #require(page.items.first)
        #expect(row.requiresDownloadStaging == (mode != .earlier))

        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let state = root.appendingPathComponent("state")
        try await PrivateStateDirectory(directory: state).prepare()
        let location = root.appendingPathComponent("image.bin")
        let journal = root.appendingPathComponent("history")
        let engine = RecoverableFileOperations(journalDirectory: journal, receivedDownloadPublicQuarantinePolicy: .sourceQualification)

        func prepare() async throws -> ReceivedFilePlan {
            if mode == .earlier {
                let version = try await session.versionHistory(for: row, in: page)
                let earlier = try #require(version.entries.first(where: { $0.requiresDownloadStaging }))
                #expect(!earlier.canReadText)
                return try await session.prepareVersionDownload(earlier.id, from: version, in: page, to: location,
                    using: engine, chosenCloudRoots: [], retaining: true, stagingIn: state)
            }
            return try await session.prepareDownload(row, in: page, to: location, using: engine,
                chosenCloudRoots: [], retaining: true, stagingIn: state)
        }

        await #expect(throws: FileOperationFailure.sourceChanged) {
            try await session.prepareDownload(row, in: page, to: location, using: engine, chosenCloudRoots: [],
                retaining: true, stagingIn: state, confirming: { false })
        }
        #expect(await wire.objectBodies == 0)
        if mode == .changed || mode == .truncated {
            await #expect(throws: S3Failure.changed) { try await prepare() }
        } else {
            let plan = try await prepare()
            #expect(!FileManager.default.fileExists(atPath: location.path))
            let saved = await engine.performReceivedFile(plan)
            #expect(saved.result.disposition == .succeeded)
            #expect(try Data(contentsOf: location) == payload)
            #expect(try location.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil)
            let cold = RecoverableFileOperations(journalDirectory: journal, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
            #expect(await cold.undo(recordID: try #require(saved.recordID)).result.disposition == .succeeded)
        }
        #expect(!FileManager.default.fileExists(atPath: location.path))
        #expect(await wire.objectBodies == 1)
        #expect(!(try FileManager.default.contentsOfDirectory(atPath: state.appendingPathComponent("s3-download-staging").path)).contains(".receiving"))
        await session.disconnect()
    }

    private actor VersionsFixture {
        static let earlier = Data("Earlier generated revision.\n".utf8)
        private static let version = "earlier+/="
        private static let marker = "cursor+/="
        private static let prefix = "Chosen%2BFolder%2F"
        private static let key = prefix + "Note%20%2B%25%20%26%20Text.txt"
        private static let decodedKey = "Chosen+Folder/" + objectName
        private var currentID = "current"
        private var historicalID = VersionsFixture.version
        private let currentData: Data
        private let earlierData: Data
        private let largeMode: LargeDownload?
        private(set) var versionLists = 0
        private(set) var versionBodies = 0
        private(set) var objectBodies = 0

        init(current: Data = S3BucketTests.bytes, earlier: Data = VersionsFixture.earlier, largeMode: LargeDownload? = nil) {
            currentData = current
            earlierData = earlier
            self.largeMode = largeMode
        }

        func changeHistoricalID() { historicalID = "wrong-historical-id" }
        func changeCurrentID() { currentID = "different-current-id" }

        func send(_ request: URLRequest, limit: Int) throws -> (Int, Data, [String: String]) {
            let method = try #require(request.httpMethod)
            let url = try #require(request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) })
            let query = Dictionary(uniqueKeysWithValues: (url.queryItems ?? []).map { ($0.name, $0.value ?? "") })
            #expect(url.scheme == "https" && url.host == "s3.us-east-1.amazonaws.com" && request.httpBody == nil)
            if url.percentEncodedPath == "/generated-bucket" {
                #expect(method == "GET" && limit == S3Listing.maximumBytes && request.value(forHTTPHeaderField: "If-Match") == nil)
                if query["versions"] == "" {
                    versionLists += 1
                    return (200, Data(try versionPage(query: query).utf8), [:])
                }
                let row = "<Contents><Key>\(Self.key)</Key><Size>\(currentData.count)</Size><ETag>\(tag)</ETag></Contents>"
                return (200, Data(xml(prefix: Self.prefix, elements: row, continuation: nil).utf8), [:])
            }
            #expect(url.percentEncodedPath == objectPath && request.value(forHTTPHeaderField: "If-Match") == tag)
            let isEarlier = query["versionId"] == Self.version
            #expect(query.isEmpty || isEarlier && url.percentEncodedQuery == "versionId=earlier%2B%2F%3D")
            let content = isEarlier ? earlierData : currentData
            let returnedID = isEarlier ? historicalID : currentID
            if isEarlier && method == "GET" { versionBodies += 1 }
            #expect(method == "GET" && limit == content.count || method == "HEAD" && limit == 0)
            #expect(request.value(forHTTPHeaderField: "Accept-Encoding") == "identity")
            var body = Data()
            if method == "GET" {
                objectBodies += 1
                body = largeMode == .truncated ? content.dropLast() : content
                if largeMode == .changed { changeCurrentID() }
            }
            return (200, body, ["ETag": tag, "Content-Length": String(content.count), "x-amz-version-id": returnedID])
        }

        private func versionPage(query: [String: String]) throws -> String {
            #expect(query["prefix"] == Self.decodedKey && query["encoding-type"] == "url" && query["max-keys"] == "100")
            let marker = query["version-id-marker"]
            #expect(marker == nil && query["key-marker"] == nil || marker == Self.marker && query["key-marker"] == Self.decodedKey)
            func row(key: String, version: String, size: Int, current: Bool = false, storage: String = "STANDARD") -> String {
                "<Version><Key>\(key)</Key><VersionId>\(version)</VersionId><IsLatest>\(current)</IsLatest><LastModified>2026-11-20T10:01:00.000Z</LastModified><Size>\(size)</Size><ETag>\(tag)</ETag><StorageClass>\(storage)</StorageClass></Version>"
            }
            let rows = if marker == nil {
                row(key: Self.key, version: "current", size: currentData.count, current: true)
                    + row(key: Self.key, version: Self.version, size: earlierData.count)
            } else {
                row(key: Self.key, version: "archived", size: 2, storage: "GLACIER")
                    + "<DeleteMarker><Key>\(Self.key)</Key><VersionId>deleted</VersionId><IsLatest>false</IsLatest></DeleteMarker>"
                    + row(key: Self.key + ".backup", version: "different-key", size: 1, current: true)
            }
            let next = marker == nil ? "<NextKeyMarker>\(Self.key)</NextKeyMarker><NextVersionIdMarker>\(Self.marker)</NextVersionIdMarker>" : ""
            return """
            <ListVersionsResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Name>generated-bucket</Name>
            <Prefix>\(Self.key)</Prefix><EncodingType>url</EncodingType><KeyMarker>\(marker == nil ? "" : Self.key)</KeyMarker>
            <VersionIdMarker>\(marker ?? "")</VersionIdMarker><IsTruncated>\(marker == nil)</IsTruncated>\(next)\(rows)</ListVersionsResult>
            """
        }
    }

    #endif

    private static func xml(prefix: String, elements: String, continuation: String?, grouped: Bool = true) -> String {
        let cursor = continuation.map { "<NextContinuationToken>\($0)</NextContinuationToken>" } ?? ""
        let delimiter = grouped ? "<Delimiter>%2F</Delimiter>" : ""
        return """
        <ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Name>generated-bucket</Name>
        <Prefix>\(prefix)</Prefix>\(delimiter)<EncodingType>url</EncodingType>
        <IsTruncated>\(continuation != nil)</IsTruncated>\(cursor)\(elements)</ListBucketResult>
        """
    }

    #if DEBUG
    private actor NameSearchFixture {
        let mode: NameSearchMode
        private(set) var calls = 0
        private var replaced = false

        init(_ mode: NameSearchMode) { self.mode = mode }

        func changeDestinationRevision() { replaced.toggle() }

        func send(_ request: URLRequest) throws -> (Int, Data, [String: String]) {
            guard request.httpMethod == "GET", request.httpBody == nil, let url = request.url, url.path == "/generated-bucket",
                  request.value(forHTTPHeaderField: "x-amz-expected-bucket-owner") == "123456789012",
                  let parts = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { throw S3Failure.changed }
            let query = Dictionary(uniqueKeysWithValues: parts.map { ($0.name, $0.value ?? "") })
            guard Set(query.keys).isSubset(of: ["prefix", "list-type", "max-keys", "encoding-type", "delimiter", "continuation-token"]),
                  query["list-type"] == "2", query["max-keys"] == "100", query["encoding-type"] == "url"
            else { throw S3Failure.changed }
            calls += 1
            let prefix = "Reports%2B2026%2F"
            func object(_ key: String, day: String = "20") -> String {
                """
                <Contents><Key>\(key)</Key><Size>4</Size><ETag>"tested"</ETag>
                <LastModified>2026-11-\(day)T00:00:00Z</LastModified></Contents>
                """
            }
            let cursor = query["continuation-token"]
            let result: String
            switch (query["prefix"], query["delimiter"]) {
            case ("Reports+2026/", "/"):
                result = xml(prefix: prefix, elements: "<CommonPrefixes><Prefix>\(prefix)North%2F</Prefix></CommonPrefixes>", continuation: nil)
            case ("Reports+2026/North/", "/"):
                result = xml(prefix: prefix + "North%2F", elements: object(prefix + "North%2FReport.txt", day: replaced ? "21" : "20"), continuation: nil)
            case ("Reports+2026/", nil):
                let body: String
                let next: String?
                switch mode {
                case .outsidePrefix: (body, next) = (object("Reports%2B2026X%2FReport.txt"), nil)
                case .unexpectedGrouping: (body, next) = ("<CommonPrefixes><Prefix>\(prefix)North%2F</Prefix></CommonPrefixes>", nil)
                case .repeatedCursor: (body, next) = ("", "continuation")
                case .oversizedSearch:
                    let page = cursor.flatMap(Int.init) ?? 0
                    (body, next) = (object(prefix + "\(page)%2FReport.txt"), String(page + 1))
                case .exact:
                    guard cursor == nil || cursor == "check+token/=" else { throw S3Failure.changed }
                    let branch = cursor == nil ? "North" : "South"
                    let omitted = object(prefix + "\(branch)%2FIgnore.txt")
                    (body, next) = (object(prefix + "\(branch)%2FReport.txt") + omitted, cursor == nil ? "check+token/=" : nil)
                }
                result = xml(prefix: prefix, elements: body, continuation: next, grouped: false)
            default: throw S3Failure.changed
            }
            return (200, Data(result.utf8), [:])
        }
    }

    private actor Fixture {
        let mode: Read
        let spaces: Bool
        private(set) var methods: [String] = []
        private var currentVersion = "original"

        init(mode: Read, spaces: Bool = false) {
            self.mode = mode
            self.spaces = spaces
        }

        func replaceVersionKeepingTag() { currentVersion = "replacement" }

        func send(_ request: URLRequest, maximum: Int) throws -> (Int, Data, [String: String]) {
            let method = try #require(request.httpMethod)
            methods.append(method)
            let url = try #require(request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) })
            let host = spaces ? "nyc3.digitaloceanspaces.com" : "s3.example.test"
            let region = spaces ? "nyc3" : "auto"
            #expect(url.scheme == "https" && url.host == host && url.port == (spaces ? nil : 8443) && url.user == nil && url.password == nil)
            #expect(request.httpBody == nil && request.value(forHTTPHeaderField: "x-amz-security-token") == (spaces ? nil : "one+temporary=token"))
            let signed = try #require(request.value(forHTTPHeaderField: "Authorization"))
            #expect(signed.contains("/\(region)/s3/aws4_request") && signed.contains("x-amz-security-token") == !spaces)
            let prefix = "Chosen%2BFolder%2F"
            if url.percentEncodedPath == "/generated-bucket" {
                #expect(method == "GET" && request.value(forHTTPHeaderField: "If-Match") == nil)
                #expect(maximum == S3Listing.maximumBytes)
                let base = "delimiter=%2F&encoding-type=url&list-type=2&max-keys=100&prefix=" + prefix
                if methods.count == 1 {
                    #expect(url.percentEncodedQuery == base)
                    let child = "<CommonPrefixes><Prefix>\(prefix)Checked%20Child%2F</Prefix></CommonPrefixes>"
                    return (200, Data(S3BucketTests.xml(prefix: prefix, elements: child, continuation: "+/=").utf8), [:])
                }
                #expect(methods.count == 2 && url.percentEncodedQuery == "continuation-token=%2B%2F%3D&" + base)
                let tag = (mode == .weakTag ? "W/" : "") + S3BucketTests.tag
                let row = "<Contents><Key>\(prefix)Note%20%2B%25%20%26%20Text.txt</Key><Size>\(S3BucketTests.bytes.count)</Size><ETag>\(tag)</ETag></Contents>"
                return (200, Data(S3BucketTests.xml(prefix: prefix, elements: row, continuation: nil).utf8), [:])
            }
            #expect(url.percentEncodedPath == S3BucketTests.objectPath && url.query == nil)
            #expect(request.value(forHTTPHeaderField: "If-Match") == S3BucketTests.tag && signed.contains(";if-match;"))
            #expect(request.value(forHTTPHeaderField: "Accept-Encoding") == "identity")
            if mode == .changedHead && method == "HEAD" { return (412, Data(), [:]) }
            if mode == .redirect && method == "GET" { return (302, Data(), ["Location": "https://elsewhere.test/untrusted"]) }
            #expect(maximum == (method == "HEAD" ? 0 : S3BucketTests.bytes.count))
            let version = mode == .changedVersion && methods.count == 5 ? "replacement" : currentVersion
            return (200, method == "HEAD" ? Data() : S3BucketTests.bytes,
                ["ETag": S3BucketTests.tag, "Content-Length": String(S3BucketTests.bytes.count), "x-amz-version-id": version])
        }
    }

    actor UploadFixture {
        let mode: Upload
        let includesOriginal: Bool
        let uploadBytes: Data
        let offersNestedFolders: Bool
        private(set) var methods: [String] = []
        private(set) var puts = 0
        private var marker: String?
        private var originalVersion = "original"
        private let copying: Duplicate?
        private let serverCopy: ServerDuplicate?
        private var sourceHeads = 0
        private let sourceSHA256 = Data(SHA256.hash(data: Data("Generated remote SHA-256".utf8))).base64EncodedString()
        private var sourceBytes: Int { serverCopy == nil ? S3BucketTests.bytes.count : 96 << 20 }
        private var targetBytes: Int { serverCopy == nil ? uploadBytes.count : sourceBytes }

        init(mode: Upload, includesOriginal: Bool = false, uploadBytes: Data = S3BucketTests.bytes,
             offersNestedFolders: Bool = false, copying: Duplicate? = nil, serverCopy: ServerDuplicate? = nil) {
            self.mode = mode
            self.includesOriginal = includesOriginal
            self.uploadBytes = uploadBytes
            self.offersNestedFolders = offersNestedFolders
            self.copying = copying
            self.serverCopy = serverCopy
            if copying != nil || serverCopy != nil { originalVersion = "source+/=" }
        }

        func setOriginalVersion(_ new: String) { originalVersion = new }

        func send(_ request: URLRequest, maximum: Int) throws -> (Int, Data, [String: String]) {
            let method = try #require(request.httpMethod)
            let url = try #require(request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) })
            #expect(url.host == "s3.us-east-1.amazonaws.com" && url.scheme == "https")
            let header = try #require(request.value(forHTTPHeaderField: "Authorization"))
            if mode == .readOnly {
                #expect(request.value(forHTTPHeaderField: "x-amz-expected-bucket-owner") == nil)
                #expect(!header.contains("x-amz-expected-bucket-owner"))
            } else {
                #expect(request.value(forHTTPHeaderField: "x-amz-expected-bucket-owner") == "000000000001")
                #expect(header.contains("x-amz-expected-bucket-owner"))
            }
            let rootPrefix = "Chosen%2BFolder%2F"
            let nested = rootPrefix + "Nested%20%2B%2F", other = rootPrefix + "Another%2F"
            if url.percentEncodedPath == "/generated-bucket" {
                #expect(method == "GET" && request.httpBody == nil)
                let requested = try #require(url.queryItems?.first(where: { $0.name == "prefix" })?.value)
                let prefix = S3SignatureV4.encode(requested)
                methods.append("LIST")
                if offersNestedFolders, prefix == rootPrefix || prefix == other {
                    let children = prefix == rootPrefix
                        ? [nested, other].map { "<CommonPrefixes><Prefix>\($0)</Prefix></CommonPrefixes>" }.joined() : ""
                    return (200, Data(S3BucketTests.xml(prefix: prefix, elements: children, continuation: nil).utf8), [:])
                }
                #expect(prefix == (offersNestedFolders ? nested : rootPrefix))
                let encoded = "Note%20%2B%25%20%26%20Text.txt"
                let row = "<Contents><Key>\(prefix)\(encoded)</Key><Size>\(targetBytes)</Size><ETag>\(S3BucketTests.tag)</ETag></Contents>"
                let original = "<Contents><Key>\(prefix)Original.txt</Key><Size>\(sourceBytes)</Size><ETag>\(S3BucketTests.tag)</ETag></Contents>"
                let elements = (includesOriginal ? original : "") + (marker != nil || mode == .preExisting ? row : "")
                return (200, Data(S3BucketTests.xml(prefix: prefix, elements: elements, continuation: nil).utf8), [:])
            }
            if includesOriginal && url.percentEncodedPath == "/generated-bucket/Chosen%2BFolder/Original.txt" {
                #expect(request.httpBody == nil && request.value(forHTTPHeaderField: "If-Match") == S3BucketTests.tag)
                #expect(method == "HEAD" || method == "GET")
                if method == "HEAD" { sourceHeads += 1 }
                methods.append(method)
                if let serverCopy {
                    #expect(method == "HEAD" && maximum == 0 && header.contains("x-amz-checksum-mode")
                        && request.value(forHTTPHeaderField: "x-amz-checksum-mode") == "ENABLED")
                    let version = serverCopy == .noVersion ? "null"
                        : serverCopy == .changedSource && sourceHeads >= 2 ? "different" : originalVersion
                    return (200, Data(), ["ETag": S3BucketTests.tag, "Content-Length": String(sourceBytes), "x-amz-version-id": version,
                        "x-amz-checksum-type": serverCopy == .compositeChecksum ? "COMPOSITE" : "FULL_OBJECT", "x-amz-checksum-sha256": sourceSHA256])
                }
                let version = copying == .changedSource && sourceHeads >= 3 ? "another" : originalVersion
                return (200, method == "GET" ? S3BucketTests.bytes : Data(),
                    ["ETag": S3BucketTests.tag, "Content-Length": String(S3BucketTests.bytes.count), "x-amz-version-id": version])
            }
            let expected = offersNestedFolders
                ? "/generated-bucket/Chosen%2BFolder/Nested%20%2B/Note%20%2B%25%20%26%20Text.txt" : S3BucketTests.objectPath
            #expect(url.percentEncodedPath == expected && url.query == nil)
            methods.append(method)
            if method == "PUT" {
                puts += 1
                if copying != nil || serverCopy != nil {
                    #expect(copying != .changedSource && maximum == S3CopyResult.maximumBytes && request.httpBody == nil)
                    let source = "/generated-bucket/Chosen%2BFolder/Original.txt?versionId=source%2B%2F%3D"
                    let fields = ["If-None-Match": "*", "x-amz-copy-source": source, "x-amz-copy-source-if-match": S3BucketTests.tag,
                        "x-amz-source-expected-bucket-owner": "000000000001", "x-amz-metadata-directive": "REPLACE",
                        "x-amz-tagging-directive": "REPLACE", "x-amz-object-annotation-directive": "EXCLUDE"]
                    for (name, value) in fields {
                        #expect(request.value(forHTTPHeaderField: name) == value && header.contains(name.lowercased()))
                    }
                    if serverCopy != nil {
                        #expect(request.value(forHTTPHeaderField: "x-amz-checksum-algorithm") == "SHA256"
                            && header.contains("x-amz-checksum-algorithm"))
                    }
                    let offered = try #require(request.value(forHTTPHeaderField: S3UploadIntent.markerHeader))
                    #expect(UUID(uuidString: offered)?.uuidString.lowercased() == offered)
                    if copying == .embeddedError || serverCopy == .embeddedError {
                        return (200, Data("<Error><Code>InternalError</Code></Error>".utf8), [:])
                    }
                    if copying == .occupied { marker = "another"; return (412, Data(), [:]) }
                    marker = offered
                    if copying == .lostReply || serverCopy == .lostReply { throw S3Failure.unavailable }
                    let xml = "<CopyObjectResult xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\"><ETag>\(S3BucketTests.tag)</ETag></CopyObjectResult>"
                    return (200, Data(xml.utf8), ["x-amz-version-id": "version-a",
                        "x-amz-copy-source-version-id": copying == .wrongCopyVersion ? "wrong" : originalVersion])
                }
                #expect(maximum == 0 && request.httpBody == uploadBytes)
                #expect(request.value(forHTTPHeaderField: "If-None-Match") == "*" && header.contains("if-none-match;"))
                let checksum = Data(SHA256.hash(data: uploadBytes)).base64EncodedString()
                #expect(request.value(forHTTPHeaderField: "x-amz-checksum-sha256") == checksum)
                let offered = try #require(request.value(forHTTPHeaderField: S3UploadIntent.markerHeader))
                #expect(UUID(uuidString: offered)?.uuidString.lowercased() == offered && header.contains(S3UploadIntent.markerHeader))
                if mode == .lateConflict { marker = "someone-else"; return (412, Data(), [:]) }
                marker = mode == .replacedMarker ? "replacement" : offered
                if mode == .lostResponse { return (503, Data(), [:]) }
                return (200, Data(), ["ETag": S3BucketTests.tag, "x-amz-version-id": "version-a", "x-amz-checksum-sha256": checksum])
            }
            #expect(request.httpBody == nil)
            guard let marker else { return (404, Data(), [:]) }
            if let serverCopy {
                #expect(method == "HEAD" && maximum == 0 && request.value(forHTTPHeaderField: "x-amz-checksum-mode") == "ENABLED")
                let digest = serverCopy == .wrongDestinationDigest ? Data(repeating: 0x7f, count: 32).base64EncodedString() : sourceSHA256
                return (200, Data(), ["ETag": S3BucketTests.tag, "Content-Length": String(targetBytes), "x-amz-version-id": "version-a",
                    S3UploadIntent.markerHeader: marker, "x-amz-checksum-type": "FULL_OBJECT", "x-amz-checksum-sha256": digest])
            }
            if method == "GET" {
                #expect(request.value(forHTTPHeaderField: "If-Match") == S3BucketTests.tag && maximum == uploadBytes.count)
            } else { #expect(method == "HEAD" && maximum == 0) }
            return (200, method == "GET" ? uploadBytes : Data(), [
                "ETag": S3BucketTests.tag, "Content-Length": String(uploadBytes.count),
                "x-amz-version-id": "version-a", S3UploadIntent.markerHeader: marker,
            ])
        }
    }
    #endif
}
