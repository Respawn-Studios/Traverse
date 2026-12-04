#if DEBUG
import AppKit
@_spi(ApplicationOwnership) @_spi(Qualification) import CloudStorage
import CryptoKit
import FileOperations
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage
@_spi(ApplicationOwnership) @_spi(Qualification) import NetworkStorage

@MainActor enum S3AWSOriginalTextSaveVerification {
    static func run(in browser: BrowserViewController, root: URL) async throws {
        let wire = Wire()
        let session = S3BucketSession(allowingAWSOriginalTextSave: true, generatedRequest: { try await wire.send($0, limit: $1) })
        let target = try S3BucketTarget(endpoint: "", bucket: Wire.bucket, prefix: "", region: "us-east-1",
            expectedBucketOwner: Wire.account, service: .amazon)
        let key = try S3AccessKey(id: "generated-key", secret: "generated-secret", sessionToken: "")
        let page = try await session.connect(to: target, using: key, permittingAWSOriginalTextSave: true)
        guard let row = page.items.first, let window = browser.viewIfLoaded?.window,
              ApplicationS3Bucket.shared.installGenerated(session, page: page, in: browser),
              let owner = browser.currentS3BucketTab else {
            throw UIVerification.Failure(message: "Open the generated Amazon S3 save fixture")
        }
        let tab = browser.activeID
        let state = root.appendingPathComponent("aws-save-activity")
        try await PrivateStateDirectory(directory: state).prepare()
        let history = S3AWSOriginalTextSaveHistory(stateDirectory: state)
        owner.awsOriginalSaveHistoryForVerification = history
        let original = try await session.readEditorDraft(row, in: page)
        let origin = S3DraftOrigin(tab: owner, draft: original, page: page, offersPublishing: false, offersAWSOriginalSave: true)
        let draft = origin.editorDraft
        guard let save = draft.originalSave, save.isAvailable(), save.title == "Save New Version in Amazon S3…" else {
            throw UIVerification.Failure(message: "The private S3 draft did not offer its native version save")
        }
        let edited = try TextDocumentValue.original(Wire.edited)
        func respond(_ title: String) async throws -> String? {
            let saving = Task { try await save.save(edited, window) { true } }
            do {
                try await UIVerification.waitUntil("Show the generated Amazon S3 Save review") { window.attachedSheet != nil }
                guard let content = window.attachedSheet?.contentView,
                      let button = UIVerification.viewTree(from: content).compactMap({ $0 as? NSButton }).first(where: { $0.title == title })
                else { throw UIVerification.Failure(message: "Find the checked Amazon S3 Save button") }
                button.performClick(nil)
                return try await saving.value
            } catch {
                saving.cancel()
                _ = try? await saving.value
                throw error
            }
        }
        let cancelled = try await respond("Cancel")
        let writesAfterCancel = await wire.writeCount
        try UIVerification.require(cancelled == nil && writesAfterCancel == 0 && save.isAvailable(),
            "Closing the review should keep the original, draft and write authority")
        let verified = try await respond("Save Version")
        let sends = await wire.writeCount
        try UIVerification.require(verified == "Saved and verified the new S3 version." && sends == 1
            && save.isAvailable() && owner.page?.id != page.id,
            "Verify one version and refresh the same editor’s authority")
        guard let refreshed = owner.page else { throw UIVerification.Failure(message: "Refresh the named S3 folder") }
        let records = try await session.pendingAWSOriginalTextSaves(in: refreshed, history: history)
        let backupReads = await wire.oldVersionReadsAfterSave
        try UIVerification.require(records.isEmpty && backupReads > 0 && refreshed.items.first?.name == Wire.name,
            "The verified save should read its previous version and retire its pending record")
        browser.closeTab(id: tab)
        await ApplicationS3Bucket.shared.closeAndDrain()
        try UIVerification.require(!save.isAvailable(), "Closing the S3 tab retires the editor action")
    }

    private actor Wire {
        static let bucket = "generated-original-save"
        static let account = "000000000001"
        static let name = "Note.txt"
        static let original = Data("Original text.\n".utf8), edited = Data("Edited text.\n".utf8)
        static let canonical = String(repeating: "a", count: 64)
        static let base = "/" + bucket
        static let object = base + "/" + name
        private var marker: String?
        private(set) var writeCount = 0
        private(set) var oldVersionReadsAfterSave = 0
        private var currentID: String { marker == nil ? "prior" : "edited" }

        func send(_ request: URLRequest, limit: Int) throws -> (Int, Data, [String: String]) {
            guard let url = request.url, let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  url.host == "s3.us-east-1.amazonaws.com", request.value(forHTTPHeaderField: "x-amz-expected-bucket-owner") == Self.account
            else { throw S3Failure.unexpectedReply }
            let query = parts.queryItems ?? []
            if request.httpMethod == "PUT" { return try save(request, address: parts) }
            guard request.httpBody == nil, let method = request.httpMethod, ["GET", "HEAD"].contains(method)
            else { throw S3Failure.unexpectedReply }
            if parts.path == Self.base && method == "GET" { return try bucketReply(query) }
            guard parts.path == Self.object else { throw S3Failure.unexpectedReply }
            func choice(_ name: String) -> String? { query.first(where: { $0.name == name })?.value }
            let id = choice("versionId") ?? currentID
            guard id == "prior" || id == currentID else { throw S3Failure.unexpectedReply }
            let data = id == "prior" ? Self.original : Self.edited
            let tag = Self.tag(data)
            guard request.value(forHTTPHeaderField: "If-Match") == nil || request.value(forHTTPHeaderField: "If-Match") == tag
            else { throw S3Failure.changed }
            if method == "GET" {
                if choice("acl") != nil { return xml("AccessControlPolicy", acl, ["x-amz-version-id": id]) }
                if choice("tagging") != nil { return xml("Tagging", "<TagSet/>", ["x-amz-version-id": id]) }
                if choice("annotation") != nil {
                    return xml("ListObjectAnnotationsOutput", "<Annotations/><Bucket>\(Self.bucket)</Bucket><Key>\(Self.name)</Key>"
                        + "<MaxAnnotationResults>1</MaxAnnotationResults><AnnotationCount>0</AnnotationCount>",
                        ["x-amz-object-version-id": id])
                }
                guard limit == data.count else { throw S3Failure.changed }
                if writeCount > 0 && id == "prior" { oldVersionReadsAfterSave += 1 }
            } else if limit != 0 { throw S3Failure.changed }
            var headers = ["Content-Type": "text/plain", "Content-Length": String(data.count), "ETag": tag, "x-amz-version-id": id,
                           "x-amz-server-side-encryption": "AES256"]
            if id == "edited" { headers["x-amz-meta-traverse-save-id"] = marker }
            return (200, method == "HEAD" ? Data() : data, headers)
        }

        private func save(_ request: URLRequest, address: URLComponents) throws -> (Int, Data, [String: String]) {
            let sha = Data(SHA256.hash(data: Self.edited)).base64EncodedString()
            guard marker == nil, address.path == Self.object, address.query == nil, request.httpBody == Self.edited,
                  request.value(forHTTPHeaderField: "If-Match") == Self.tag(Self.original),
                  request.value(forHTTPHeaderField: "x-amz-checksum-sha256") == sha,
                  request.value(forHTTPHeaderField: "x-amz-server-side-encryption") == "AES256",
                  let offered = request.value(forHTTPHeaderField: "x-amz-meta-traverse-save-id"),
                  UUID(uuidString: offered)?.uuidString.lowercased() == offered else { throw S3Failure.changed }
            writeCount += 1
            marker = offered
            return (200, Data(), ["ETag": Self.tag(Self.edited), "x-amz-version-id": currentID,
                "x-amz-server-side-encryption": "AES256", "x-amz-checksum-type": "FULL_OBJECT", "x-amz-checksum-sha256": sha])
        }

        private func bucketReply(_ query: [URLQueryItem]) throws -> (Int, Data, [String: String]) {
            let header = "<Name>\(Self.bucket)</Name><EncodingType>url</EncodingType><IsTruncated>false</IsTruncated>"
            if query.contains(where: { $0.name == "list-type" }) {
                let data = currentID == "prior" ? Self.original : Self.edited
                return xml("ListBucketResult", header + "<Prefix/><Delimiter>%2F</Delimiter>"
                    + "<Contents><Key>\(Self.name)</Key><ETag>\(Self.tag(data))</ETag><Size>\(data.count)</Size></Contents>")
            }
            if query.contains(where: { $0.name == "versions" }) {
                func row(_ id: String, _ data: Data) -> String {
                    "<Version><Key>\(Self.name)</Key><VersionId>\(id)</VersionId><IsLatest>\(id == currentID)</IsLatest>"
                        + "<ETag>\(Self.tag(data))</ETag><Size>\(data.count)</Size><StorageClass>STANDARD</StorageClass></Version>"
                }
                return xml("ListVersionsResult", header + "<Prefix>\(Self.name)</Prefix>"
                    + (marker == nil ? "" : row("edited", Self.edited)) + row("prior", Self.original))
            }
            guard query.count == 1 else { throw S3Failure.unexpectedReply }
            switch query.first?.name {
            case "versioning": return xml("VersioningConfiguration", "<Status>Enabled</Status>")
            case "ownershipControls": return xml("OwnershipControls", "<Rule><ObjectOwnership>BucketOwnerEnforced</ObjectOwnership></Rule>")
            case "object-lock": return missing("ObjectLockConfigurationNotFoundError")
            case "lifecycle": return missing("NoSuchLifecycleConfiguration")
            case "acl": return xml("AccessControlPolicy", acl)
            case "publicAccessBlock":
                return xml("PublicAccessBlockConfiguration", "<BlockPublicAcls>true</BlockPublicAcls><IgnorePublicAcls>true</IgnorePublicAcls>"
                    + "<BlockPublicPolicy>true</BlockPublicPolicy><RestrictPublicBuckets>true</RestrictPublicBuckets>")
            case "policy": return missing("NoSuchBucketPolicy")
            case "replication": return missing("ReplicationConfigurationNotFoundError")
            case "encryption":
                return xml("ServerSideEncryptionConfiguration",
                    "<Rule><ApplyServerSideEncryptionByDefault><SSEAlgorithm>AES256</SSEAlgorithm></ApplyServerSideEncryptionByDefault></Rule>")
            default: throw S3Failure.unexpectedReply
            }
        }

        private var acl: String {
            let id = "<ID>\(Self.canonical)</ID>"
            return "<Owner>\(id)</Owner><AccessControlList><Grant><Grantee>\(id)<Type>CanonicalUser</Type></Grantee>"
                + "<Permission>FULL_CONTROL</Permission></Grant></AccessControlList>"
        }

        private func missing(_ code: String) -> (Int, Data, [String: String]) {
            (404, Data("<Error><Code>\(code)</Code></Error>".utf8), [:])
        }
        private func xml(_ root: String, _ contents: String, _ headers: [String: String] = [:]) -> (Int, Data, [String: String]) {
            (200, Data("<\(root) xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\">\(contents)</\(root)>".utf8), headers)
        }
        private static func tag(_ bytes: Data) -> String {
            "\"" + Insecure.MD5.hash(data: bytes).map { String(format: "%02x", $0) }.joined() + "\""
        }
    }
}
#endif
