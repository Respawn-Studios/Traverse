import CryptoKit
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import CloudStorage
import FileOperations
import Foundation
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import LocalStorage
import Testing

@Suite struct R2OriginalTextSaveTests {
    @Test func r2VerifiedSaveRetainsBackupForExactReadOnlyConnection() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (session, page, draft) = try await fixture.draft()
        #expect(session.allowsR2OriginalTextSave && page.permitsR2OriginalTextSave && !page.canUpload)
        let outcome = try await session.saveR2OriginalText(Fixture.edit(), from: draft, in: page, history: fixture.history) { true }
        guard case .verified(let review) = outcome else { Issue.record("Conditional Save did not verify"); return }
        #expect(await fixture.wire.puts == 1)
        #expect(await fixture.wire.hadExactBackupAtPUT)
        #expect(try await fixture.history.readBackup(review).encoded == Fixture.original)
        await session.disconnect()

        let (cold, reopened) = try await fixture.connect(permitsSave: false)
        #expect(cold.allowsR2OriginalTextSave && !reopened.permitsR2OriginalTextSave)
        let records = try await cold.pendingR2OriginalTextSaves(in: reopened, history: fixture.history)
        #expect(records.map(\.id) == [review.id])
        let pending = try #require(records.first)
        #expect(pending.backupByteCount == Fixture.original.count)
        #expect(try await cold.checkR2OriginalTextSave(pending, in: reopened, history: fixture.history) == .matchingSubmission)
        #expect(try await fixture.history.readBackup(pending).encoded == Fixture.original)
        #expect(await fixture.wire.puts == 1)
    }

    @Test func r2OriginalSaveConsentAndReviewBindCredentialAndRoot() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let disabled = fixture.session(allowsSave: false)
        await #expect(throws: R2OriginalTextSaveFailure.unavailable) {
            try await disabled.connect(to: fixture.target(), using: fixture.access(), permittingR2OriginalTextSave: true)
        }
        let (readOnly, page) = try await fixture.connect(permitsSave: false)
        let row = try #require(page.items.first)
        await #expect(throws: R2OriginalTextSaveFailure.unavailable) { try await readOnly.readR2OriginalTextDraft(row, in: page) }

        let (author, selected, draft) = try await fixture.draft()
        guard case .verified(let review) = try await author.saveR2OriginalText(Fixture.edit(), from: draft, in: selected,
            history: fixture.history, confirming: { true }) else { Issue.record("Generated backup missing"); return }
        for (accessID, prefix, host) in [("other-key", Fixture.prefix, Fixture.host), (Fixture.accessID, "Other", Fixture.host),
                                        (Fixture.accessID, Fixture.prefix, Fixture.otherHost)] {
            let (other, shown) = try await fixture.connect(accessID: accessID, prefix: prefix, host: host)
            let observedRequests = await fixture.wire.objectRequests
            #expect(try await other.pendingR2OriginalTextSaves(in: shown, history: fixture.history).isEmpty)
            await #expect(throws: R2OriginalTextSaveFailure.changed) {
                try await other.checkR2OriginalTextSave(review, in: shown, history: fixture.history)
            }
            await #expect(throws: R2OriginalTextSaveFailure.changed) {
                try await other.retireR2OriginalTextSaveBackup(review, in: shown, history: fixture.history) { true }
            }
            await #expect(throws: R2OriginalTextSaveFailure.changed) {
                try await other.saveR2OriginalText(Fixture.edit(), from: draft, in: shown, history: fixture.history) { true }
            }
            #expect(await fixture.wire.objectRequests == observedRequests)
        }
        #expect(await fixture.wire.puts == 1)
    }

    @Test func r2CheckedSaveDoesNotAdoptSameBytesWithADifferentTag() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (session, page) = try await fixture.connect()
        let editor = try await session.readEditorDraft(#require(page.items.first), in: page)
        let checked = try await session.readR2OriginalTextDraft(matching: editor, in: page)
        #expect(checked.contents.encoded == Fixture.original)
        await fixture.wire.replaceTagKeepingBytes()
        await #expect(throws: R2OriginalTextSaveFailure.changed) {
            try await session.readR2OriginalTextDraft(matching: editor, in: page)
        }
        #expect(await fixture.wire.current == Fixture.original)
        #expect(await fixture.wire.puts == 0)
    }

    @Test func r2SaveLeavesTheOriginalWhenTheLocalBackupStoreIsUnavailable() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (session, page, draft) = try await fixture.draft()
        let unavailable = fixture.root.appendingPathComponent("r2-verified-text-backups")
        try Data("Generated obstruction".utf8).write(to: unavailable, options: .withoutOverwriting)
        let activity = try await session.r2OriginalTextSaveActivity(in: page, history: fixture.history)
        #expect(activity.verifiedBackupsUnavailable && activity.entries.isEmpty)
        await #expect(throws: R2OriginalTextSaveFailure.backupUnavailable) {
            try await session.saveR2OriginalText(Fixture.edit(), from: draft, in: page, history: fixture.history) { true }
        }
        #expect(await fixture.wire.puts == 0)
        #expect(await fixture.wire.current == Fixture.original)
    }

    @Test func r2RetiringVerifiedBackupIsLocalAndAllowsASeparateSave() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (writer, page, draft) = try await fixture.draft()
        let first = try await writer.saveR2OriginalText(Fixture.edit(), from: draft, in: page, history: fixture.history) { true }
        guard case .verified = first else { Issue.record("First Save did not verify"); return }
        let (reader, previous) = try await fixture.connect(permitsSave: false)
        let records = try await reader.pendingR2OriginalTextSaves(in: previous, history: fixture.history)
        let record = try #require(records.first)
        #expect(try await reader.checkR2OriginalTextSave(record, in: previous, history: fixture.history) == .matchingSubmission)
        let current = try await reader.list(previous.folder)
        let beforeRetirement = await fixture.wire.methods
        await #expect(throws: R2OriginalTextSaveFailure.changed) {
            try await reader.retireR2OriginalTextSaveBackup(record, in: previous, history: fixture.history) { true }
        }
        await #expect(throws: R2OriginalTextSaveFailure.changed) {
            try await reader.retireR2OriginalTextSaveBackup(record, in: current, history: fixture.history) { false }
        }
        #expect(try await fixture.history.readBackup(record).encoded == Fixture.original)
        try await reader.retireR2OriginalTextSaveBackup(record, in: current, history: fixture.history) { true }
        #expect(try await reader.pendingR2OriginalTextSaves(in: current, history: fixture.history).isEmpty)
        await #expect(throws: R2OriginalTextSaveFailure.backupUnavailable) { try await fixture.history.readBackup(record) }
        #expect(await fixture.wire.methods == beforeRetirement)
        #expect(await fixture.wire.current == Fixture.edited)

        let refreshed = try await writer.list(page.folder)
        let item = try #require(refreshed.items.first)
        let next = try await writer.readR2OriginalTextDraft(item, in: refreshed)
        let changed = try TextDocumentValue.original(Fixture.secondEdit)
        let second = try await writer.saveR2OriginalText(changed, from: next, in: refreshed, history: fixture.history) { true }
        guard case .verified(let nextReview) = second else { Issue.record("Separate Save did not verify"); return }
        #expect(try await fixture.history.readBackup(nextReview).encoded == Fixture.edited)
        #expect(await fixture.wire.puts == 2)
        let finalMethods = await fixture.wire.methods
        #expect(!finalMethods.contains("DELETE"))
    }

    @Test func r2ActivityRefusesRetirementWhileSaveHoldsTheRecord() async throws {
        let fixture = try Fixture(mode: .stopAfter)
        defer { fixture.remove() }
        let (writer, page, draft) = try await fixture.draft()
        let (reader, reviewPage) = try await fixture.connect(permitsSave: false)
        let worker = Task {
            try await writer.saveR2OriginalText(Fixture.edit(), from: draft, in: page, history: fixture.history) { true }
        }
        do {
            try await fixture.waitForHold()
            let record = try #require(await fixture.wire.submittedRecord)
            let methods = await fixture.wire.methods
            await #expect(throws: S3Failure.busy) {
                try await writer.retireR2OriginalTextSaveBackup(record, in: page, history: fixture.history) { true }
            }
            await #expect(throws: R2OriginalTextSaveFailure.backupUnavailable) {
                try await reader.retireR2OriginalTextSaveBackup(record, in: reviewPage, history: fixture.history) { true }
            }
            #expect(await fixture.wire.methods == methods)
            worker.cancel()
            let result = try await worker.value
            guard case .needsReview = result else { Issue.record("Live Save did not settle for review"); return }
            #expect(try await fixture.history.readBackup(record).encoded == Fixture.original)
        } catch {
            worker.cancel(); _ = await worker.result; throw error
        }
    }

    @Test func r2ConsecutiveVerifiedSavesKeepBothBeforeImagesAndBindTheCurrentObject() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (writer, page, draft) = try await fixture.draft()
        guard case .verified(let first) = try await writer.saveR2OriginalText(Fixture.edit(), from: draft, in: page,
            history: fixture.history, confirming: { true }) else { Issue.record("First save wasn’t verified"); return }
        #expect(first.canContinueEditing && first.verifiedAt != nil)
        let refreshed = try await writer.list(page.folder)
        let rebound = try await writer.rebindR2OriginalTextDraft(first, in: refreshed)
        #expect(rebound.contents.encoded == Fixture.edited)
        let next = try await writer.readR2OriginalTextDraft(matching: rebound, in: refreshed)
        let secondContents = try TextDocumentValue.original(Fixture.secondEdit)
        guard case .verified(let second) = try await writer.saveR2OriginalText(secondContents, from: next, in: refreshed,
            history: fixture.history, confirming: { true }) else { Issue.record("Second save wasn’t verified"); return }
        #expect(second.canContinueEditing && second.id != first.id)
        #expect(try await fixture.history.readBackup(first).encoded == Fixture.original)
        #expect(try await fixture.history.readBackup(second).encoded == Fixture.edited)
        let latest = try await writer.list(refreshed.folder)
        let archived = try await writer.pendingR2OriginalTextSaves(in: latest, history: fixture.history)
        #expect(Set(archived.map(\.id)) == Set([first.id, second.id]))
        #expect(archived.allSatisfy { $0.verifiedAt != nil && !$0.canContinueEditing })
        await #expect(throws: R2OriginalTextSaveFailure.changed) { try await writer.rebindR2OriginalTextDraft(first, in: latest) }
        await fixture.wire.changeMetadataOnly()
        await #expect(throws: R2OriginalTextSaveFailure.changed) { try await writer.rebindR2OriginalTextDraft(second, in: latest) }
        #expect(await fixture.wire.puts == 2)
    }

    @Test func r2VerifiedWriteWithAnUnavailableArchiveRetainsTheBackupAndHoldsAnotherSave() async throws {
        let fixture = try Fixture(mode: .archiveUnavailableAfterPut)
        defer { fixture.remove() }
        let (writer, page, draft) = try await fixture.draft()
        guard case .verified(let receipt) = try await writer.saveR2OriginalText(Fixture.edit(), from: draft, in: page,
            history: fixture.history, confirming: { true }) else { Issue.record("The remote write didn’t settle as verified"); return }
        #expect(!receipt.canContinueEditing && receipt.verifiedAt == nil)
        #expect(try await fixture.history.readBackup(receipt).encoded == Fixture.original)
        let refreshed = try await writer.list(page.folder)
        let activity = try await writer.r2OriginalTextSaveActivity(in: refreshed, history: fixture.history)
        #expect(activity.verifiedBackupsUnavailable && activity.entries.map(\.id) == [receipt.id])
        let current = try await writer.readR2OriginalTextDraft(#require(refreshed.items.first), in: refreshed)
        try FileManager.default.removeItem(at: fixture.root.appendingPathComponent("r2-verified-text-backups"))
        await #expect(throws: R2OriginalTextSaveFailure.awaitingReview) {
            try await writer.saveR2OriginalText(TextDocumentValue.original(Fixture.secondEdit), from: current, in: refreshed,
                history: fixture.history) { true }
        }
        #expect(await fixture.wire.puts == 1)
    }

    enum ReplyMode: Equatable, Sendable {
        case verified, precondition, lost, wrongMarker, wrongDigest, stopBefore, stopAfter, archiveUnavailableAfterPut
    }

    @Test(arguments: [ReplyMode.precondition, .lost, .wrongMarker, .wrongDigest])
    func r2RefusalAndUncertainSaveStayReadOnlyInActivity(_ mode: ReplyMode) async throws {
        let fixture = try Fixture(mode: mode)
        defer { fixture.remove() }
        let (session, page, draft) = try await fixture.draft()
        let outcome = try await session.saveR2OriginalText(Fixture.edit(), from: draft, in: page, history: fixture.history) { true }
        let state: R2OriginalTextSaveStatus = mode == .lost ? .matchingSubmission : .differentObject
        switch (mode, outcome) {
        case (.precondition, .sawPreconditionFailure):
            #expect(await fixture.wire.current == Fixture.otherBytes)
        case (.lost, .needsReview), (.wrongMarker, .needsReview), (.wrongDigest, .needsReview): break
        default: Issue.record("Unexpected conditional Save outcome")
        }
        let records = try await session.pendingR2OriginalTextSaves(in: page, history: fixture.history)
        let review = try #require(records.first)
        #expect(records.count == 1)
        #expect(try await fixture.history.readBackup(review).encoded == Fixture.original)
        #expect(try await session.checkR2OriginalTextSave(review, in: page, history: fixture.history) == state)
        #expect(await fixture.wire.puts == 1)
        #expect(await fixture.wire.hadExactBackupAtPUT)
    }

    enum Unsupported: CaseIterable, Equatable, Sendable { case custom, encryption, gzip, mime, noStorageClass, cache, headers }

    @Test(arguments: Unsupported.allCases)
    func r2OriginalSaveDeclinesUnqualifiedMetadata(_ unsupported: Unsupported) async throws {
        let fixture = try Fixture(unsupported: unsupported)
        defer { fixture.remove() }
        let (session, page) = try await fixture.connect()
        let item = try #require(page.items.first)
        await #expect(throws: R2OriginalTextSaveFailure.unsupportedMetadata) {
            try await session.readR2OriginalTextDraft(item, in: page)
        }
        #expect(await fixture.wire.puts == 0)
        #expect(try await session.pendingR2OriginalTextSaves(in: page, history: fixture.history).isEmpty)
    }

    @Test func r2OriginalSaveRefusesSameTagMetadataChangeBeforeSubmission() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (session, page, draft) = try await fixture.draft()
        await fixture.wire.changeMetadataOnly()
        await #expect(throws: R2OriginalTextSaveFailure.changed) {
            try await session.saveR2OriginalText(Fixture.edit(), from: draft, in: page, history: fixture.history) { true }
        }
        #expect(await fixture.wire.puts == 0)
        #expect(try await session.pendingR2OriginalTextSaves(in: page, history: fixture.history).isEmpty)
    }

    @Test(arguments: [ReplyMode.stopBefore, .stopAfter])
    func r2OriginalSaveStopsAtTheSubmissionBoundary(_ mode: ReplyMode) async throws {
        let fixture = try Fixture(mode: mode)
        defer { fixture.remove() }
        let (session, page, draft) = try await fixture.draft()
        let worker = Task {
            try await session.saveR2OriginalText(Fixture.edit(), from: draft, in: page, history: fixture.history) { true }
        }
        do { try await fixture.waitForHold() }
        catch { worker.cancel(); _ = await worker.result; throw error }
        worker.cancel()
        let outcome = try await worker.value
        switch (mode, outcome) {
        case (.stopBefore, .notSubmitted), (.stopAfter, .needsReview): break
        default: Issue.record("Unexpected Stop outcome")
        }
        let pending = try await session.pendingR2OriginalTextSaves(in: page, history: fixture.history)
        let review = try #require(pending.first)
        #expect(try await fixture.history.readBackup(review).encoded == Fixture.original)
        #expect(try await session.checkR2OriginalTextSave(review, in: page, history: fixture.history)
            == (mode == .stopBefore ? .matchingOriginal : .matchingSubmission))
        if mode == .stopBefore {
            await #expect(throws: R2OriginalTextSaveFailure.awaitingReview) {
                try await session.saveR2OriginalText(Fixture.edit(), from: draft, in: page, history: fixture.history) { true }
            }
        }
        #expect(await fixture.wire.puts == (mode == .stopBefore ? 0 : 1))
    }
}

private extension R2OriginalTextSaveTests {
    struct Fixture {
        static let host = String(repeating: "1", count: 32) + ".eu.r2.cloudflarestorage.com"
        static let otherHost = String(repeating: "2", count: 32) + ".us.r2.cloudflarestorage.com"
        static let bucket = "generated-bucket", prefix = "Chosen+Folder", name = "Note.txt", accessID = "generated-key"
        static let key = prefix + "/" + name
        static let creationID = "00000000-0000-0000-0000-000000000001"
        static let original = Data("Generated before\n".utf8), edited = Data("Generated after\n".utf8)
        static let secondEdit = Data("Another generated edit\n".utf8)
        static let otherBytes = Data("Someone else's synthetic text\n".utf8)
        let root: URL
        let wire: Wire
        let history: R2OriginalTextSaveHistory

        init(mode: ReplyMode = .verified, unsupported: Unsupported? = nil) throws {
            let local = try LocalStorageTestFixtures.directory()
            root = local; history = .init(stateDirectory: local)
            wire = Wire(root: local, mode: mode, unsupported: unsupported)
        }
        func remove() { try? FileManager.default.removeItem(at: root) }
        static func edit() throws -> TextDocumentValue { try .original(edited) }

        func session(allowsSave: Bool = true) -> S3BucketSession {
            S3BucketSession(allowingR2OriginalTextSave: allowsSave, generatedRequest: { [wire] in try await wire.send($0, limit: $1) })
        }
        func target(prefix: String = Self.prefix, host: String = Self.host) throws -> S3BucketTarget {
            try .init(endpoint: "https://" + host, bucket: Self.bucket, prefix: prefix, region: "auto", service: .cloudflare)
        }
        func access(_ id: String = Self.accessID) throws -> S3AccessKey { try .init(id: id, secret: "fixture-only", sessionToken: "") }
        func connect(permitsSave: Bool = true, accessID: String = Self.accessID, prefix: String = Self.prefix,
                     host: String = Self.host) async throws -> (S3BucketSession, S3BucketPage) {
            let session = session()
            let page = try await session.connect(to: target(prefix: prefix, host: host), using: access(accessID),
                permittingNewObjects: false, permittingR2OriginalTextSave: permitsSave)
            return (session, page)
        }
        func draft() async throws -> (S3BucketSession, S3BucketPage, R2OriginalTextDraft) {
            let (session, page) = try await connect()
            let item = try #require(page.items.first)
            return (session, page, try await session.readR2OriginalTextDraft(item, in: page))
        }
        func waitForHold() async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while !(await wire.holding) {
                guard ContinuousClock.now < deadline else { throw S3Failure.unexpectedReply }
                try await Task.sleep(for: .milliseconds(5))
            }
        }
    }

    actor Wire {
        let root: URL
        let mode: ReplyMode
        let unsupported: Unsupported?
        private var tag = "\"" + String(repeating: "a", count: 32) + "\""
        private var date = "Tue, 01 Dec 2026 00:00:00 GMT"
        private var mime = "text/plain; charset=utf-8"
        private var writeID: String?
        private var heads = 0
        private(set) var puts = 0, objectRequests = 0
        private(set) var holding = false, hadExactBackupAtPUT = false
        private(set) var current = Fixture.original
        private(set) var methods: [String] = []
        private(set) var submittedRecord: R2OriginalTextSaveReview?

        init(root: URL, mode: ReplyMode, unsupported: Unsupported?) {
            self.root = root; self.mode = mode; self.unsupported = unsupported
        }

        func changeMetadataOnly() { mime = "text/plain" }
        func replaceTagKeepingBytes() { tag = "\"" + String(repeating: "c", count: 32) + "\"" }

        func send(_ request: URLRequest, limit: Int) async throws -> (Int, Data, [String: String]) {
            let route = try #require(request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) })
            let method = try #require(request.httpMethod)
            methods.append(method)
            if route.path == "/" + Fixture.bucket {
                let query = try #require(route.queryItems)
                let prefix = try #require(query.first { $0.name == "prefix" }?.value)
                let grouped = query.contains(.init(name: "delimiter", value: "/"))
                #expect(method == "GET" && request.httpBody == nil)
                return (200, listing(prefix: prefix, grouped: grouped), [:])
            }
            guard route.path == "/" + Fixture.bucket + "/" + Fixture.key, route.query == nil else { throw S3Failure.changed }
            objectRequests += 1
            if method == "PUT" { return try await put(request, limit: limit) }
            if let offered = request.value(forHTTPHeaderField: "If-Match"), offered != tag { return (412, Data(), [:]) }
            guard ["HEAD", "GET"].contains(method), request.httpBody == nil else { throw S3Failure.changed }
            if method == "HEAD" {
                #expect(limit == 0)
                heads += 1
                if mode == .stopBefore && heads == 5 { try await stopHold() }
            } else { #expect(limit == current.count) }
            return (200, method == "HEAD" ? Data() : current, metadata())
        }

        private func put(_ request: URLRequest, limit: Int) async throws -> (Int, Data, [String: String]) {
            let submitted = try #require(request.httpBody)
            let marker = try #require(request.value(forHTTPHeaderField: R2OriginalTextMetadata.writeIDHeader))
            let authorization = try #require(request.value(forHTTPHeaderField: "Authorization"))
            #expect(submitted == (puts == 0 ? Fixture.edited : Fixture.secondEdit)
                && limit == 0 && request.value(forHTTPHeaderField: "If-Match") == tag
                && request.value(forHTTPHeaderField: "If-None-Match") == nil
                && request.value(forHTTPHeaderField: "Content-MD5") == Data(Insecure.MD5.hash(data: submitted)).base64EncodedString()
                && request.value(forHTTPHeaderField: "x-amz-storage-class") == "STANDARD"
                && request.value(forHTTPHeaderField: "Content-Type") == mime
                && request.value(forHTTPHeaderField: S3UploadIntent.markerHeader) == Fixture.creationID
                && authorization.contains("Credential=" + Fixture.accessID + "/")
                && authorization.contains("if-match") && authorization.contains(R2OriginalTextMetadata.writeIDHeader))
            let namespace = root.appendingPathComponent("r2-original-text-saves", isDirectory: true)
            let record = namespace.appendingPathComponent("original-text-save-" + marker.uppercased() + ".json")
            let sealed = try JSONDecoder().decode(R2OriginalTextSaveIntent.self, from: Data(contentsOf: record))
            submittedRecord = .init(intent: sealed)
            hadExactBackupAtPUT = sealed.original == current && sealed.originalTag == tag
                && sealed.key == Fixture.key && sealed.writeID == marker && sealed.submittedDigest == R2OriginalTextSaveIntent.digest(submitted)
            puts += 1
            tag = "\"" + String(repeating: puts == 1 ? "b" : "c", count: 32) + "\""
            date = "Wed, 02 Dec 2026 00:00:00 GMT"
            if mode == .precondition { current = Fixture.otherBytes; return (412, Data(), [:]) }
            current = submitted
            writeID = mode == .wrongMarker ? Fixture.creationID : marker
            if mode == .wrongDigest { current[0] = 65 }
            if mode == .lost { throw S3Failure.changed }
            if mode == .stopAfter { try await stopHold() }
            if mode == .archiveUnavailableAfterPut {
                try Data("Generated obstruction".utf8).write(to: root.appendingPathComponent("r2-verified-text-backups"),
                                                             options: .withoutOverwriting)
            }
            return (200, Data(), ["ETag": tag])
        }

        private func stopHold() async throws {
            holding = true
            try await Task.sleep(for: .seconds(10))
        }

        private func listing(prefix: String, grouped: Bool) -> Data {
            let delimiter = grouped ? "<Delimiter>%2F</Delimiter>" : ""
            let storage = unsupported == .noStorageClass ? "" : "<StorageClass>STANDARD</StorageClass>"
            let row = Fixture.key.hasPrefix(prefix) ? """
                <Contents><Key>\(S3SignatureV4.encode(Fixture.key))</Key><Size>\(current.count)</Size><ETag>\(tag)</ETag>\(storage)</Contents>
                """ : ""
            return Data("""
                <ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Name>\(Fixture.bucket)</Name>
                <Prefix>\(S3SignatureV4.encode(prefix))</Prefix>\(delimiter)<EncodingType>url</EncodingType>
                <IsTruncated>false</IsTruncated>\(row)</ListBucketResult>
                """.utf8)
        }

        private func metadata() -> [String: String] {
            var headers = ["Content-Type": mime, "ETag": tag, "Last-Modified": date, "Content-Length": String(current.count),
                           S3UploadIntent.markerHeader: Fixture.creationID]
            headers[R2OriginalTextMetadata.writeIDHeader] = writeID
            switch unsupported {
            case .custom: headers["X-Amz-Meta-Other"] = "fixture"
            case .encryption: headers["x-amz-server-side-encryption-customer-algorithm"] = "AES256"
            case .gzip: headers["Content-Encoding"] = "gzip"
            case .mime: headers["Content-Type"] = "text/html"
            case .cache: headers["Cache-Control"] = "private"
            case .headers: for index in 0..<100 { headers["x-test-\(index)"] = "" }
            case .noStorageClass, nil: break
            }
            return headers
        }
    }
}
