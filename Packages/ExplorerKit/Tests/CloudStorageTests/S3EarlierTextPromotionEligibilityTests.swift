import FileOperations
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import CloudStorage
import Foundation
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import LocalStorage
import Testing

@Suite struct S3EarlierTextPromotionEligibilityTests {
    enum Submission: CaseIterable, Equatable, Sendable {
        case accepted, lost, missingVersionID, embeddedError, precondition, suspendedAtSend, lostPrior, lateSameTag
    }

    enum Mode: CaseIterable, Equatable, Sendable {
        case checked, owner, suspended, missingVersioning, missingLockBody, wrongLockCode, activeLock, deniedLock, acl, aclType,
             aclVersion, tags, annotations, annotationVersion, metadata

        var refusal: S3EarlierTextPromotionFailure? {
            switch self {
            case .checked: nil
            case .owner: .ownership
            case .suspended, .missingVersioning: .versioning
            case .missingLockBody, .wrongLockCode, .activeLock, .deniedLock: .objectLock
            case .acl, .aclType, .aclVersion: .acl
            case .tags: .tags
            case .annotations, .annotationVersion: .annotations
            case .metadata: .metadata
            }
        }
    }

    @Test(arguments: Mode.allCases)
    func earlierTextEligibilityRequiresPositiveProtectionFacts(_ mode: Mode) async throws {
        let wire = Wire(mode)
        let session = S3BucketSession(generatedRequest: { try await wire.send($0, limit: $1) })
        let target = try S3BucketTarget(endpoint: "", bucket: Wire.bucket, prefix: "Team", region: "us-east-1",
            expectedBucketOwner: Wire.owner, service: .amazon)
        let access = try S3AccessKey(id: "generated", secret: "generated-secret", sessionToken: "")
        let page = try await session.connect(to: target, using: access, permittingNewObjects: false)
        let row = try #require(page.items.first)
        let versions = try await session.versionHistory(for: row, in: page)
        let earlier = try #require(versions.entries.first)
        #expect(!page.canUpload)
        if let failure = mode.refusal {
            await #expect(throws: failure) {
                try await session.checkEarlierTextPromotionEligibility(earlier.id, from: versions, in: page) { true }
            }
        } else {
            try await session.checkEarlierTextPromotionEligibility(earlier.id, from: versions, in: page) { true }
            #expect(await wire.checkedBucketLock)
            #expect(await wire.objectQueries == ["acl:current", "tagging:current", "annotation:current",
                                                  "acl:earlier+version", "tagging:earlier+version", "annotation:earlier+version"])
        }
        let methods = await wire.methods
        #expect(methods.allSatisfy { $0 == "GET" || $0 == "HEAD" })
    }

    @Test func earlierTextProtectionParsersRefuseExtraFieldsAndPagination() throws {
        let oversized = Data(repeating: 32, count: S3EarlierTextPromotionEligibility.xmlLimit + 1)
        #expect(throws: S3EarlierTextPromotionFailure.objectLock) {
            try S3EarlierTextPromotionEligibility.requireNoObjectLock(.init(status: 404, headers: [:], body: oversized))
        }
        let next = Wire.annotatedRows(count: 0, next: "<NextContinuationToken>more</NextContinuationToken>")
        #expect(throws: S3EarlierTextPromotionFailure.annotations) {
            try S3EarlierTextPromotionEligibility.requireEmptyAnnotations(
                .init(status: 200, headers: ["x-amz-object-version-id": Wire.earlier], body: Data(next.utf8)),
                bucket: Wire.bucket, key: Wire.key, version: Wire.earlier)
        }
    }

    @Test(arguments: Submission.allCases)
    func earlierTextPromotionSubmitsOnceAndReadsBackExactVersions(_ submission: Submission) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let history = S3EarlierTextPromotionHistory(stateDirectory: root)
        let wire = Wire(.checked, submission: submission)
        let (session, page) = try await Self.connected(wire, permittingPromotion: true)
        let row = try #require(page.items.first)
        let versions = try await session.versionHistory(for: row, in: page)
        let earlier = try #require(versions.entries.first)
        let plan = try await session.prepareEarlierTextPromotion(earlier.id, from: versions, in: page) { true }
        #expect(await wire.puts == 0)
        let outcome = try await session.promoteEarlierTextVersion(plan, in: page, history: history) { true }
        let review: S3EarlierTextPromotionReview
        switch outcome {
        case .verified(let found, let versionID):
            #expect(submission == .accepted && versionID == Wire.publishedID)
            review = found
        case .sawPreconditionFailure(let found):
            #expect(submission == .precondition)
            review = found
        case .needsReview(let found):
            #expect(submission != .accepted && submission != .precondition)
            review = found
        case .notSubmitted:
            Issue.record("This scenario should submit exactly one guarded CopyObject.")
            return
        }
        #expect(await wire.puts == 1)
        await #expect(throws: S3EarlierTextPromotionFailure.changed) {
            try await session.promoteEarlierTextVersion(plan, in: page, history: history) { true }
        }
        await session.disconnect()

        let (reader, readPage) = try await Self.connected(wire, permittingPromotion: false)
        let coldHistory = S3EarlierTextPromotionHistory(stateDirectory: root)
        let cold = try await reader.pendingEarlierTextPromotions(in: readPage, history: coldHistory)
        #expect(cold.map(\.id) == [review.id])
        let saved = try #require(cold.first)
        #expect(try await reader.readEarlierTextPromotionBackup(saved, in: readPage, history: coldHistory).encoded == Wire.currentBytes)
        let status = try await reader.checkEarlierTextPromotion(saved, in: readPage, history: coldHistory)
        switch submission {
        case .accepted, .lost, .missingVersionID: #expect(status == .matchingCurrentVersion(Wire.publishedID))
        case .embeddedError, .precondition: #expect(status == .previousVersionStillCurrent)
        case .suspendedAtSend, .lostPrior, .lateSameTag: #expect(status == .needsReview)
        }
        let methods = await wire.methods
        #expect(methods.filter { $0 == "PUT" }.count == 1)
        #expect(methods.allSatisfy { ["GET", "HEAD", "PUT"].contains($0) })
    }

    @Test(arguments: [false, true])
    func earlierTextPromotionStopsWhenRetentionChangesBeforeSubmission(addsNull: Bool) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let history = S3EarlierTextPromotionHistory(stateDirectory: root)
        let wire = Wire(.checked, submission: .accepted)
        let (session, page) = try await Self.connected(wire, permittingPromotion: true)
        let versions = try await session.versionHistory(for: #require(page.items.first), in: page)
        let earlier = try #require(versions.entries.first)
        let plan = try await session.prepareEarlierTextPromotion(earlier.id, from: versions, in: page) { true }
        await wire.changeRetention(addsNull: addsNull)
        let outcome = try await session.promoteEarlierTextVersion(plan, in: page, history: history) { true }
        guard case .notSubmitted = outcome else { Issue.record("Unsettled retention should prevent submission."); return }
        #expect(await wire.puts == 0)
        let local = try await session.pendingEarlierTextPromotions(in: page, history: history)
        #expect(local.count == 1)
        let review = try #require(local.first)
        let (differentKey, differentPage) = try await Self.connected(wire, permittingPromotion: false, keyID: "other")
        #expect(try await differentKey.pendingEarlierTextPromotions(in: differentPage, history: history).isEmpty)
        let beforeWrongAccount = await wire.methods.count
        await #expect(throws: S3EarlierTextPromotionFailure.changed) {
            try await differentKey.checkEarlierTextPromotion(review, in: differentPage, history: history)
        }
        #expect(await wire.methods.count == beforeWrongAccount)
    }

    @Test func earlierTextPromotionRechecksTheReservedBackupAfterTheLastHead() async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let history = S3EarlierTextPromotionHistory(stateDirectory: root)
        let wire = Wire(.checked, submission: .accepted)
        let (session, page) = try await Self.connected(wire, permittingPromotion: true)
        let versions = try await session.versionHistory(for: #require(page.items.first), in: page)
        let earlier = try #require(versions.entries.first)
        let plan = try await session.prepareEarlierTextPromotion(earlier.id, from: versions, in: page) { true }
        await wire.atFinalHead {
            let custody = root.appendingPathComponent("s3-earlier-text-promotions", isDirectory: true)
            let entries = try FileManager.default.contentsOfDirectory(at: custody, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.hasPrefix("earlier-text-") && $0.pathExtension == "json" }
            let receipt = try #require(entries.count == 1 ? entries.first : nil)
            let bytes = try Data(contentsOf: receipt)
            try FileManager.default.moveItem(at: receipt, to: root.appendingPathComponent("HeldReceipt.json"))
            try bytes.write(to: receipt, options: .withoutOverwriting)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: receipt.path)
        }
        let outcome = try await session.promoteEarlierTextVersion(plan, in: page, history: history) { true }
        guard case .notSubmitted(let review) = outcome else {
            Issue.record("A replacement of the locked record must refuse before provider submission.")
            return
        }
        #expect(await wire.reachedFinalHead)
        #expect(await wire.puts == 0)
        #expect(try await session.pendingEarlierTextPromotions(in: page, history: history).map(\.id) == [review.id])
        #expect(try await session.readEarlierTextPromotionBackup(review, in: page, history: history).encoded == Wire.currentBytes)
    }

    @Test func earlierTextPromotionNeedsWriteConsentAndCurrentConfirmation() async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let history = S3EarlierTextPromotionHistory(stateDirectory: root)
        let wire = Wire(.checked, submission: .accepted)
        let (reader, readPage) = try await Self.connected(wire, permittingPromotion: false)
        let readHistory = try await reader.versionHistory(for: #require(readPage.items.first), in: readPage)
        let readEarlier = try #require(readHistory.entries.first)
        await #expect(throws: S3EarlierTextPromotionFailure.unavailable) {
            try await reader.prepareEarlierTextPromotion(readEarlier.id, from: readHistory, in: readPage) { true }
        }
        let (writer, page) = try await Self.connected(wire, permittingPromotion: true)
        let versions = try await writer.versionHistory(for: #require(page.items.first), in: page)
        let earlier = try #require(versions.entries.first)
        let plan = try await writer.prepareEarlierTextPromotion(earlier.id, from: versions, in: page) { true }
        await #expect(throws: S3EarlierTextPromotionFailure.changed) {
            try await writer.promoteEarlierTextVersion(plan, in: page, history: history) { false }
        }
        #expect(await wire.puts == 0)
        #expect(try await writer.pendingEarlierTextPromotions(in: page, history: history).isEmpty)
    }

    enum SaveSubmission: CaseIterable, Equatable, Sendable {
        case accepted, acceptedAtLimit, lost, knownConflict, unknownConflict, suspended, sameETagVersion
    }

    @Test(arguments: SaveSubmission.allCases)
    func awsOriginalTextSaveBindsTheNumberedOriginalAndChecksOneWrite(_ submission: SaveSubmission) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let history = S3AWSOriginalTextSaveHistory(stateDirectory: root)
        let wire = Wire(.checked, saveSubmission: submission)
        let (writer, page) = try await Self.connected(wire, permittingPromotion: false, permittingSave: true)
        let row = try #require(page.items.first)
        let local = try await writer.readEditorDraft(row, in: page)
        let draft = try await writer.readAWSOriginalTextDraft(matching: local, in: page) { true }
        #expect(draft.originalVersionID == "current")
        #expect(await wire.puts == 0)
        let edited = try TextDocumentValue.original(Wire.editedBytes)
        await #expect(throws: S3AWSOriginalTextSaveFailure.changed) {
            try await writer.saveAWSOriginalText(edited, from: draft, in: page, history: history) { false }
        }
        #expect(try await writer.pendingAWSOriginalTextSaves(in: page, history: history).isEmpty)
        let outcome = try await writer.saveAWSOriginalText(edited, from: draft, in: page, history: history) { true }
        switch outcome {
        case .verified(let receipt, let retained):
            #expect((submission == .accepted || submission == .acceptedAtLimit) && receipt.versionID == Wire.publishedID && !retained)
            let refreshed = try await writer.list(page.folder)
            if submission == .acceptedAtLimit {
                #expect(!receipt.canSaveAnotherVersion)
                await #expect(throws: S3AWSOriginalTextSaveFailure.historyLimit) {
                    try await writer.rebindAWSOriginalTextDraft(receipt, in: refreshed)
                }
            } else {
                let rebound = try await writer.rebindAWSOriginalTextDraft(receipt, in: refreshed)
                #expect(rebound.contents == edited)
                let current = try await writer.readAWSOriginalTextDraft(matching: rebound, in: refreshed) { true }
                #expect(current.originalVersionID == Wire.publishedID)
                await wire.replaceCurrentWithEqualBytes()
                await #expect(throws: S3AWSOriginalTextSaveFailure.changed) {
                    try await writer.rebindAWSOriginalTextDraft(receipt, in: refreshed)
                }
            }
        case .refused: #expect(submission == .knownConflict)
        case .needsReview: #expect(submission != .accepted && submission != .acceptedAtLimit && submission != .knownConflict)
        case .stoppedWithLocalRecord: Issue.record("The fixture must be able to settle its private record.")
        }
        let methods = await wire.methods
        #expect(methods.filter { $0 == "PUT" }.count == 1 && !methods.contains("DELETE"))
        let (reader, readPage) = try await Self.connected(wire, permittingPromotion: false)
        let cold = try await reader.pendingAWSOriginalTextSaves(in: readPage, history: history)
        if submission == .accepted || submission == .acceptedAtLimit || submission == .knownConflict {
            #expect(cold.isEmpty)
            return
        }
        #expect(cold.count == 1)
        let record = try #require(cold.first)
        #expect(try await reader.readAWSOriginalTextBackup(record, in: readPage, history: history).encoded == Wire.currentBytes)
        let status = try await reader.checkAWSOriginalTextSave(record, in: readPage, history: history)
        switch submission {
        case .lost: #expect(status == .verifiedCurrentVersion(Wire.publishedID))
        case .unknownConflict: #expect(status == .priorVersionStillCurrent)
        case .suspended, .sameETagVersion: #expect(status == .needsReview)
        default: Issue.record("The exact settled case had a retained record.")
        }
        let (other, otherPage) = try await Self.connected(wire, permittingPromotion: false, keyID: "other-generated")
        #expect(try await other.pendingAWSOriginalTextSaves(in: otherPage, history: history).isEmpty)
        await #expect(throws: S3AWSOriginalTextSaveFailure.changed) {
            try await other.checkAWSOriginalTextSave(record, in: otherPage, history: history)
        }
        if submission == .lost {
            let (otherWriter, otherWritePage) = try await Self.connected(wire, permittingPromotion: false,
                permittingSave: true, keyID: "other-generated")
            let otherRow = try #require(otherWritePage.items.first)
            let cached = try await otherWriter.readEditorDraft(otherRow, in: otherWritePage)
            let checked = try await otherWriter.readAWSOriginalTextDraft(matching: cached, in: otherWritePage) { true }
            let newText = try TextDocumentValue.original(Data("New draft from another connection.\n".utf8))
            await #expect(throws: S3AWSOriginalTextSaveFailure.awaitingReview) {
                try await otherWriter.saveAWSOriginalText(newText, from: checked, in: otherWritePage, history: history) { true }
            }
        }
        #expect(await wire.puts == 1)
    }

    @Test func awsOriginalTextSaveRequiresFreshWriteConsentAndRetainsTheEarlierPromotionGate() async throws {
        let wire = Wire(.checked, saveSubmission: .accepted)
        let (reader, page) = try await Self.connected(wire, permittingPromotion: false)
        let file = try #require(page.items.first)
        let draft = try await reader.readEditorDraft(file, in: page)
        await #expect(throws: S3AWSOriginalTextSaveFailure.unavailable) {
            try await reader.readAWSOriginalTextDraft(matching: draft, in: page) { true }
        }
        #expect(await wire.puts == 0)
        let (promotion, promotionPage) = try await Self.connected(wire, permittingPromotion: true)
        #expect(promotionPage.permitsAWSVersionPromotion && !promotionPage.permitsAWSOriginalTextSave)
        await promotion.disconnect()
    }

    private static func connected(_ wire: Wire, permittingPromotion: Bool, permittingSave: Bool = false,
        keyID: String = "generated") async throws -> (S3BucketSession, S3BucketPage) {
        let session = S3BucketSession(allowingAWSVersionPromotion: permittingPromotion, allowingAWSOriginalTextSave: permittingSave,
            generatedRequest: { try await wire.send($0, limit: $1) })
        let target = try S3BucketTarget(endpoint: "", bucket: Wire.bucket, prefix: "Team", region: "us-east-1",
            expectedBucketOwner: Wire.owner, service: .amazon)
        let access = try S3AccessKey(id: keyID, secret: "generated-secret", sessionToken: "")
        let page = try await session.connect(to: target, using: access, permittingNewObjects: permittingPromotion || permittingSave,
            permittingAWSVersionPromotion: permittingPromotion, permittingAWSOriginalTextSave: permittingSave)
        return (session, page)
    }

    private actor Wire {
        static let owner = "000000000001", bucket = "generated-bucket", key = "Team/Note.txt", earlier = "earlier+version"
        static let publishedID = "published+version"
        static let currentBytes = Data("Generated current\n".utf8), priorBytes = Data("Generated earlier\n".utf8)
        static let currentTag = S3EarlierTextPromotionVersion.dataTag(currentBytes), priorTag = S3EarlierTextPromotionVersion.dataTag(priorBytes)
        static let editedBytes = Data("Verified new editor text.\n".utf8)
        static let editedTag = S3EarlierTextPromotionVersion.dataTag(editedBytes)
        static let namespace = "http://s3.amazonaws.com/doc/2006-03-01/"
        static let canonical = String(repeating: "a", count: 64)
        let mode: Mode
        let submission: Submission?
        let saveSubmission: SaveSubmission?
        private(set) var checkedBucketLock = false
        private(set) var objectQueries: [String] = [], methods: [String] = []
        private(set) var puts = 0
        private var published: String?
        private var hasExternalSameBytes = false
        private var addsNull = false
        private var lifecycle = false
        private var passedRetention = false
        private var finalHeadAction: (@Sendable () throws -> Void)?
        private(set) var reachedFinalHead = false
        init(_ mode: Mode, submission: Submission? = nil, saveSubmission: SaveSubmission? = nil) {
            self.mode = mode
            self.submission = submission
            self.saveSubmission = saveSubmission
        }

        func atFinalHead(_ action: @escaping @Sendable () throws -> Void) { finalHeadAction = action }

        func replaceCurrentWithEqualBytes() { hasExternalSameBytes = true }

        func changeRetention(addsNull: Bool) {
            if addsNull { self.addsNull = true }
            else { lifecycle = true }
        }

        func send(_ request: URLRequest, limit: Int) throws -> (Int, Data, [String: String]) {
            let url = try #require(request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) })
            let method = try #require(request.httpMethod)
            methods.append(method)
            #expect(url.host == "s3.us-east-1.amazonaws.com")
            #expect(request.value(forHTTPHeaderField: "x-amz-expected-bucket-owner") == Self.owner)
            #expect(request.value(forHTTPHeaderField: "Authorization")?.contains("x-amz-expected-bucket-owner") == true)
            let query = Dictionary(uniqueKeysWithValues: (url.queryItems ?? []).map { ($0.name, $0.value ?? "") })
            if method == "PUT" {
                try #require(url.path == "/" + Self.bucket + "/" + Self.key && query.isEmpty)
                if let saveSubmission { return try save(request, limit: limit, outcome: saveSubmission) }
                return try copy(request, limit: limit)
            }
            #expect(["GET", "HEAD"].contains(method) && request.httpBody == nil)
            if url.path == "/" + Self.bucket { return try bucketReply(query, limit: limit) }
            guard url.path == "/" + Self.bucket + "/" + Self.key else { throw S3Failure.changed }
            if method == "HEAD", query.isEmpty, passedRetention, let action = finalHeadAction {
                finalHeadAction = nil
                try action()
                reachedFinalHead = true
            }
            let version = query["versionId"] ?? latest
            if version == "current" && puts > 0 && submission == .lostPrior { return (404, Data(), [:]) }
            guard ["current", Self.earlier, Self.publishedID, "null", "external-same-bytes"].contains(version) else { throw S3Failure.changed }
            if let control = ["acl", "tagging", "annotation"].first(where: { query[$0] != nil }) {
                #expect(limit == S3EarlierTextPromotionEligibility.xmlLimit && query["versionId"] == version)
                objectQueries.append(control + ":" + version)
                return sidecar(control, version: version, query: query)
            }
            let (tag, bytes) = content(for: version)
            if let condition = request.value(forHTTPHeaderField: "If-Match") { #expect(condition == tag) }
            else { #expect(method == "HEAD" && query.isEmpty && (submission != nil || saveSubmission != nil)) }
            #expect(method == "HEAD" ? limit == 0
                : limit == bytes.count && (query["versionId"] == version || saveSubmission != nil && query.isEmpty))
            var headers = ["ETag": tag, "Content-Length": String(bytes.count), "x-amz-version-id": version,
                           "Content-Type": "text/plain", "x-amz-server-side-encryption": "AES256"]
            if mode == .metadata && version == Self.earlier { headers["x-amz-meta-other"] = "fixture" }
            if version == Self.publishedID || version == "null" {
                let marker = saveSubmission == nil ? S3EarlierTextPromotionIntent.markerHeader : S3AWSOriginalTextSaveIntent.markerHeader
                headers[marker] = published
            }
            return (200, method == "HEAD" ? Data() : bytes, headers)
        }

        private var latest: String {
            if hasExternalSameBytes { return "external-same-bytes" }
            if published != nil { return submission == .suspendedAtSend || saveSubmission == .suspended ? "null" : Self.publishedID }
            return "current"
        }

        private func content(for version: String) -> (String, Data) {
            if version == "current" { return (Self.currentTag, Self.currentBytes) }
            if saveSubmission != nil, version == Self.publishedID || version == "null" || version == "external-same-bytes" {
                return (Self.editedTag, Self.editedBytes)
            }
            return (Self.priorTag, Self.priorBytes)
        }

        private func save(_ request: URLRequest, limit: Int, outcome: SaveSubmission) throws -> (Int, Data, [String: String]) {
            puts += 1
            let digest = S3EarlierTextPromotionVersion.sha256(Self.editedBytes).base64EncodedString()
            #expect(puts == 1 && request.httpBody == Self.editedBytes && limit == S3EarlierTextPromotionEligibility.xmlLimit)
            #expect(request.value(forHTTPHeaderField: "If-Match") == Self.currentTag)
            #expect(request.value(forHTTPHeaderField: "x-amz-copy-source") == nil)
            #expect(request.value(forHTTPHeaderField: "x-amz-storage-class") == "STANDARD")
            #expect(request.value(forHTTPHeaderField: "x-amz-server-side-encryption") == "AES256")
            #expect(request.value(forHTTPHeaderField: "Content-Type") == "text/plain")
            #expect(request.value(forHTTPHeaderField: "x-amz-checksum-sha256") == digest)
            #expect(request.value(forHTTPHeaderField: "Authorization")?.contains("x-amz-checksum-sha256") == true)
            let marker = try #require(request.value(forHTTPHeaderField: S3AWSOriginalTextSaveIntent.markerHeader))
            #expect(UUID(uuidString: marker)?.uuidString.lowercased() == marker)
            if outcome == .knownConflict {
                return (412, Data("<Error><Code>PreconditionFailed</Code></Error>".utf8), [:])
            }
            if outcome == .unknownConflict { return (412, Data("<Error><Code>Other</Code></Error>".utf8), [:]) }
            published = marker
            if outcome == .lost { throw S3Failure.unavailable }
            return (200, Data(), ["ETag": Self.editedTag, "x-amz-version-id": latest,
                "x-amz-server-side-encryption": "AES256", "x-amz-checksum-type": "FULL_OBJECT", "x-amz-checksum-sha256": digest])
        }

        private func copy(_ request: URLRequest, limit: Int) throws -> (Int, Data, [String: String]) {
            let submission = try #require(submission)
            puts += 1
            #expect(puts == 1 && request.httpBody == nil && limit == S3EarlierTextPromotionEligibility.xmlLimit)
            #expect(request.value(forHTTPHeaderField: "If-Match") == Self.currentTag)
            #expect(request.value(forHTTPHeaderField: "x-amz-copy-source-if-match") == Self.priorTag)
            #expect(request.value(forHTTPHeaderField: "x-amz-copy-source") == "/" + Self.bucket + "/" + Self.key + "?versionId=earlier%2Bversion")
            #expect(request.value(forHTTPHeaderField: "x-amz-source-expected-bucket-owner") == Self.owner)
            #expect(request.value(forHTTPHeaderField: "x-amz-metadata-directive") == "REPLACE")
            #expect(request.value(forHTTPHeaderField: "x-amz-tagging-directive") == "REPLACE")
            #expect(request.value(forHTTPHeaderField: "x-amz-object-annotation-directive") == "EXCLUDE")
            #expect(request.value(forHTTPHeaderField: "x-amz-storage-class") == "STANDARD")
            #expect(request.value(forHTTPHeaderField: "x-amz-server-side-encryption") == "AES256")
            #expect(request.value(forHTTPHeaderField: "Content-Type") == "text/plain")
            #expect(request.value(forHTTPHeaderField: "Authorization")?.contains("x-amz-source-expected-bucket-owner") == true)
            let marker = try #require(request.value(forHTTPHeaderField: "x-amz-meta-traverse-promotion-id"))
            #expect(UUID(uuidString: marker)?.uuidString.lowercased() == marker)
            if submission == .precondition { return (412, Data(), [:]) }
            let newID = submission == .suspendedAtSend ? "null" : Self.publishedID
            var headers = ["x-amz-version-id": newID, "x-amz-copy-source-version-id": Self.earlier]
            if submission == .embeddedError { return (200, Data("<Error><Code>InternalError</Code></Error>".utf8), headers) }
            published = marker
            if submission == .lost { throw S3Failure.unavailable }
            if submission == .missingVersionID { headers["x-amz-version-id"] = nil }
            let result = "<CopyObjectResult><LastModified>2026-12-02T00:00:00Z</LastModified>"
                + "<ETag>\(Self.priorTag)</ETag></CopyObjectResult>"
            return (200, Data(result.utf8), headers)
        }

        private func bucketReply(_ query: [String: String], limit: Int) throws -> (Int, Data, [String: String]) {
            let prefix = query["prefix"] ?? ""
            let encoded = S3SignatureV4.encode(Self.key)
            if query["list-type"] == "2" {
                let (tag, data) = content(for: latest)
                return xml("ListBucketResult", "<Name>\(Self.bucket)</Name><Prefix>\(S3SignatureV4.encode(prefix))</Prefix>"
                    + "<EncodingType>url</EncodingType><Delimiter>%2F</Delimiter><IsTruncated>false</IsTruncated>"
                    + "<Contents><Key>\(encoded)</Key><Size>\(data.count)</Size><ETag>\(tag)</ETag></Contents>")
            }
            if query["versions"] != nil {
                if finalHeadAction != nil && query["max-keys"] == "4" { passedRetention = true }
                func row(_ id: String, _ tag: String, _ count: Int, _ latest: Bool) -> String {
                    "<Version><Key>\(encoded)</Key><VersionId>\(id)</VersionId><IsLatest>\(latest)</IsLatest>"
                    + "<LastModified>2026-12-01T00:00:00Z</LastModified><ETag>\(tag)</ETag><Size>\(count)</Size>"
                    + "<StorageClass>STANDARD</StorageClass></Version>"
                }
                var rows = row(Self.earlier, Self.priorTag, Self.priorBytes.count, false)
                if latest == "current" || submission != .lostPrior {
                    rows = row("current", Self.currentTag, Self.currentBytes.count, latest == "current") + rows
                }
                if latest != "current" {
                    let (tag, bytes) = content(for: latest)
                    rows = row(latest, tag, bytes.count, true) + rows
                }
                if saveSubmission == .acceptedAtLimit {
                    rows += row("archive-1", Self.priorTag, Self.priorBytes.count, false)
                    rows += row("archive-2", Self.priorTag, Self.priorBytes.count, false)
                }
                if addsNull { rows += row("null", Self.currentTag, Self.currentBytes.count, false) }
                if published != nil && (submission == .lateSameTag || saveSubmission == .sameETagVersion) {
                    rows += row("same-etag-newer", Self.currentTag, Self.currentBytes.count, false)
                }
                return xml("ListVersionsResult", "<Name>\(Self.bucket)</Name><Prefix>\(encoded)</Prefix><EncodingType>url</EncodingType>"
                    + "<IsTruncated>false</IsTruncated>" + rows)
            }
            if query["versioning"] != nil {
                let state = mode == .suspended || latest == "null" ? "Suspended" : "Enabled"
                return xml("VersioningConfiguration", mode == .missingVersioning ? "" : "<Status>\(state)</Status>")
            }
            let xmlLimit: Int
            if query["publicAccessBlock"] != nil {
                xmlLimit = S3BucketPublicAccess.maximumBytes
            } else if query["encryption"] != nil {
                xmlLimit = S3BucketEncryption.maximumBytes
            } else {
                xmlLimit = S3EarlierTextPromotionEligibility.xmlLimit
            }
            #expect(limit == xmlLimit)
            if query["ownershipControls"] != nil {
                return xml("OwnershipControls", "<Rule><ObjectOwnership>\(mode == .owner ? "ObjectWriter" : "BucketOwnerEnforced")"
                    + "</ObjectOwnership></Rule>")
            }
            if query["lifecycle"] != nil {
                if lifecycle { return xml("LifecycleConfiguration", "<Rule><ID>active</ID></Rule>") }
                return (404, Data("<Error><Code>NoSuchLifecycleConfiguration</Code></Error>".utf8), [:])
            }
            if saveSubmission != nil {
                if query["publicAccessBlock"] != nil {
                    return xml("PublicAccessBlockConfiguration", "<BlockPublicAcls>true</BlockPublicAcls><IgnorePublicAcls>true</IgnorePublicAcls>"
                        + "<BlockPublicPolicy>true</BlockPublicPolicy><RestrictPublicBuckets>true</RestrictPublicBuckets>")
                }
                if query["encryption"] != nil {
                    return xml("ServerSideEncryptionConfiguration",
                        "<Rule><ApplyServerSideEncryptionByDefault><SSEAlgorithm>AES256</SSEAlgorithm></ApplyServerSideEncryptionByDefault></Rule>")
                }
                if query["policy"] != nil { return (404, Data("<Error><Code>NoSuchBucketPolicy</Code></Error>".utf8), [:]) }
                if query["replication"] != nil { return (404, Data("<Error><Code>ReplicationConfigurationNotFoundError</Code></Error>".utf8), [:]) }
                if query["acl"] != nil {
                    let owner = "<ID>\(Self.canonical)</ID>"
                    return xml("AccessControlPolicy", "<Owner>\(owner)</Owner><AccessControlList><Grant><Grantee>\(owner)"
                        + "<Type>CanonicalUser</Type></Grantee><Permission>FULL_CONTROL</Permission></Grant></AccessControlList>")
                }
            }
            guard query["object-lock"] != nil else { throw S3Failure.changed }
            checkedBucketLock = true
            if mode == .activeLock { return xml("ObjectLockConfiguration", "<ObjectLockEnabled>Enabled</ObjectLockEnabled>") }
            if mode == .missingLockBody { return (404, Data(), [:]) }
            if mode == .deniedLock { return (403, Data(), [:]) }
            let code = mode == .wrongLockCode ? "NoSuchBucket" : "ObjectLockConfigurationNotFoundError"
            return (404, Data("<Error><Code>\(code)</Code><RequestId>generated</RequestId></Error>".utf8), [:])
        }

        private func sidecar(_ kind: String, version: String, query: [String: String]) -> (Int, Data, [String: String]) {
            let current = version == "current"
            let echo = ["x-amz-version-id": version]
            switch kind {
            case "acl":
                let type = mode == .aclType && !current ? "Group" : "CanonicalUser"
                let grantee = current
                    ? "<Grantee><ID>\(Self.canonical)</ID><Type>\(type)</Type></Grantee>"
                    : "<Grantee xmlns:xsi=\"http://www.w3.org/2001/XMLSchema-instance\" xsi:type=\"\(type)\"><ID>\(Self.canonical)</ID></Grantee>"
                let grant = "<Grant>\(grantee)<Permission>FULL_CONTROL</Permission></Grant>"
                let inner = "<Owner><ID>\(Self.canonical)</ID></Owner><AccessControlList>"
                    + grant + (mode == .acl && !current ? grant : "") + "</AccessControlList>"
                let headers = mode == .aclVersion && !current ? [:] : echo
                if current { return (200, Data("<AccessControlPolicy>\(inner)</AccessControlPolicy>".utf8), headers) }
                return xml("AccessControlPolicy", inner, headers)
            case "tagging":
                let tags = mode == .tags && !current ? "<Tag><Key>fixture</Key><Value>present</Value></Tag>" : ""
                return xml("Tagging", "<TagSet>\(tags)</TagSet>", echo)
            default:
                #expect(query["max-annotation-results"] == "1" && query["annotation-prefix"] == nil)
                let version = mode == .annotationVersion && !current ? "wrong" : version
                let count = mode == .annotations && !current ? 1 : 0
                return (200, Data(Self.annotatedRows(count: count).utf8), ["x-amz-object-version-id": version])
            }
        }

        static func annotatedRows(count: Int, next: String = "") -> String {
            "<ListObjectAnnotationsOutput xmlns=\"\(namespace)\"><Annotations/><Bucket>\(bucket)</Bucket><Key>\(key)</Key>"
                + "<MaxAnnotationResults>1</MaxAnnotationResults><AnnotationCount>\(count)</AnnotationCount>\(next)</ListObjectAnnotationsOutput>"
        }

        private func xml(_ root: String, _ inner: String, _ headers: [String: String] = [:]) -> (Int, Data, [String: String]) {
            (200, Data("<\(root) xmlns=\"\(Self.namespace)\">\(inner)</\(root)>".utf8), headers)
        }
    }
}
