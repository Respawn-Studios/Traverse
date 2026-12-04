#if DEBUG
import FileOperations
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import CloudStorage
import Foundation
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import LocalStorage
import Testing

@Suite struct ProviderS3VersionHistoryTests {
    @Test(arguments: [S3ObjectStorageService.backblaze, .digitalOcean, .wasabi])
    func listsOnlyTheSelectedKeyThenReadsExactVersionsForComparisonAndLocalDownload(_ service: S3ObjectStorageService) async throws {
        let wire = Wire(service: service)
        let (session, page, item) = try await connect(wire)
        #expect(item.name == "Agenda + résumé.txt")
        let history = try await session.versionHistory(for: item, in: page)
        let earlier = try #require(history.entries.first { $0.canReadText })
        #expect(history.entries.count == 5 && !history.isIncomplete && history.canCompareCurrentText)
        #expect(earlier.storageClass == (service == .backblaze ? nil : .standard))
        #expect(earlier.canDownload && !earlier.requiresDownloadStaging)
        #expect(history.entries.filter(\.canDownload).count == 1)
        #expect(history.glacierArchiveCount == 0)
        #expect(history.entries.allSatisfy { !$0.canCopyToNewObject && !history.canOfferEarlierTextPromotion($0.id) })
        #expect(!page.canUpload && !page.canReviewDeletedObjects && !page.canReviewArchiveRestores
            && !page.canCheckObjectVersionMetadata(item))
        #expect(await wire.versionLists == 2)
        #expect(await wire.bodyVersions.isEmpty)

        let selected = try await session.readTextVersion(earlier.id, from: history, in: page)
        #expect(selected.encoded == Wire.earlierBytes)
        let compared = try await session.compareTextVersion(earlier.id, from: history, in: page)
        #expect(compared.left.encoded == Wire.earlierBytes && compared.right.encoded == Wire.currentBytes)
        #expect(await wire.bodyVersions == [Wire.earlierID, Wire.currentID, Wire.earlierID])

        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = root.appendingPathComponent("history")
        let engine = RecoverableFileOperations(journalDirectory: journal, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let occupied = root.appendingPathComponent("Occupied.txt")
        try Data([0x41]).write(to: occupied, options: .withoutOverwriting)
        await #expect(throws: FileOperationFailure.conflict) {
            try await session.prepareVersionDownload(earlier.id, from: history, in: page, to: occupied,
                using: engine, chosenCloudRoots: [], retaining: true)
        }
        #expect(await wire.bodyVersions.count == 3)
        await #expect(throws: S3Failure.uploadUnavailable) {
            try await session.copyEarlierVersion(earlier.id, from: history, named: "New.txt", in: page,
                history: S3UploadHistory(stateDirectory: root)) { true }
        }
        await #expect(throws: S3Failure.deletedObjectsUnavailable) { try await session.deletedObjects(in: page) }
        #expect(await wire.bodyVersions.count == 3)

        let destination = root.appendingPathComponent("Earlier.txt")
        let plan = try await session.prepareVersionDownload(earlier.id, from: history, in: page, to: destination,
            using: engine, chosenCloudRoots: [], retaining: true)
        let saved = await engine.performReceivedFile(plan)
        #expect(saved.result.disposition == .succeeded)
        #expect(try Data(contentsOf: destination) == Wire.earlierBytes)
        #expect(try destination.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil)
        let cold = RecoverableFileOperations(journalDirectory: journal, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        #expect(await cold.undo(recordID: try #require(saved.recordID)).result.disposition == .succeeded)
        #expect(!FileManager.default.fileExists(atPath: destination.path))
        #expect(try Data(contentsOf: occupied) == Data([0x41]))
        #expect(await wire.bodyVersions == [Wire.earlierID, Wire.currentID, Wire.earlierID, Wire.earlierID])
    }

    @Test(arguments: [ReadRefusal.wrongPreflightVersion, .missingGetVersion, .newLatestAfterRead])
    func spacesNeverFallsBackToCurrentWhenTheNumberedResponseCannotBeBound(_ refusal: ReadRefusal) async throws {
        let wire = Wire(service: .digitalOcean)
        let (session, page, item) = try await connect(wire)
        let history = try await session.versionHistory(for: item, in: page)
        let earlier = try #require(history.entries.first { $0.canReadText })
        await wire.refuseRead(refusal)
        await #expect(throws: S3Failure.changed) { try await session.readTextVersion(earlier.id, from: history, in: page) }
        #expect(await wire.bodyVersions == (refusal == .wrongPreflightVersion ? [] : [Wire.earlierID]))
    }

    @Test func canReadEarlierTextWithoutComparingAnUnqualifiedCurrentStorageClass() async throws {
        let wire = Wire(currentStorageClass: "UNRECOGNIZED")
        let (session, page, item) = try await connect(wire)
        let history = try await session.versionHistory(for: item, in: page)
        let earlier = try #require(history.entries.first { $0.canReadText })
        #expect(!history.canCompareCurrentText)
        await #expect(throws: S3Failure.unsupportedObject) {
            try await session.compareTextVersion(earlier.id, from: history, in: page)
        }
        #expect(await wire.bodyVersions.isEmpty)
        #expect(try await session.readTextVersion(earlier.id, from: history, in: page).encoded == Wire.earlierBytes)
    }

    enum ReadRefusal: CaseIterable, Sendable {
        case wrongPreflightVersion, liveRead, missingGetVersion, wrongGetTag, wrongGetLength, partialGet, shortGetBody
        case wrongVersionAfterRead, newLatestAfterRead
    }

    @Test(arguments: ReadRefusal.allCases)
    func refusesUnboundOrIncompleteResponses(_ refusal: ReadRefusal) async throws {
        let wire = Wire()
        let (session, page, item) = try await connect(wire)
        let history = try await session.versionHistory(for: item, in: page)
        let earlier = try #require(history.entries.first { $0.canReadText })
        await wire.refuseRead(refusal)
        await #expect(throws: S3Failure.changed) { try await session.readTextVersion(earlier.id, from: history, in: page) }
        switch refusal {
        case .wrongPreflightVersion, .liveRead: #expect(await wire.bodyVersions.isEmpty)
        default: #expect(await wire.bodyVersions == [Wire.earlierID])
        }
    }

    enum HistoryRefusal: CaseIterable, Sendable {
        case noCurrentVersion, wrongListPrefix, wrongMarkerEcho, missingMarkerEcho, missingEncodingEcho, deletedCurrent
    }

    @Test(arguments: HistoryRefusal.allCases)
    func refusesMissingCurrentAndWrongListScope(_ refusal: HistoryRefusal) async throws {
        let wire = Wire()
        let (session, page, item) = try await connect(wire)
        await wire.refuseHistory(refusal)
        let expected: S3Failure = switch refusal {
        case .noCurrentVersion, .deletedCurrent: .changed
        case .wrongListPrefix, .wrongMarkerEcho, .missingMarkerEcho, .missingEncodingEcho: .unexpectedReply
        }
        await #expect(throws: expected) { try await session.versionHistory(for: item, in: page) }
        #expect(await wire.bodyVersions.isEmpty)
    }

    @Test(arguments: [S3ObjectStorageService.backblaze, .digitalOcean, .wasabi])
    func refusesEarlierVersionFromAnotherPageOrAccountAndGenericPresetCannotListVersions(_ service: S3ObjectStorageService) async throws {
        let wire = Wire(service: service)
        let (session, page, item) = try await connect(wire)
        let history = try await session.versionHistory(for: item, in: page)
        let earlier = try #require(history.entries.first { $0.canReadText })
        let refreshed = try await session.list(page.folder)
        await #expect(throws: S3Failure.changed) {
            try await session.readTextVersion(earlier.id, from: history, in: refreshed)
        }
        let otherWire = Wire(accessID: "other-key", service: service)
        let (otherSession, otherPage, _) = try await connect(otherWire, accessID: "other-key")
        await #expect(throws: S3Failure.changed) {
            try await otherSession.readTextVersion(earlier.id, from: history, in: otherPage)
        }

        let genericWire = Wire(service: service)
        let (generic, genericPage, genericItem) = try await connect(genericWire, generic: true)
        await #expect(throws: S3Failure.versionHistoryUnavailable) {
            try await generic.versionHistory(for: genericItem, in: genericPage)
        }
        #expect(await wire.bodyVersions.isEmpty)
        #expect(await otherWire.versionLists == 0)
        #expect(await genericWire.versionLists == 0)
    }

    @Test(arguments: [false, true])
    func wasabiRefusesWhenLatestIsDeletedEvenIfHeadStillReportsTheOriginal(_ duringRead: Bool) async throws {
        let wire = Wire(service: .wasabi)
        let (session, page, item) = try await connect(wire)
        let history = try await session.versionHistory(for: item, in: page)
        let earlier = try #require(history.entries.first { $0.canReadText })
        await wire.deleteLatest(duringRead: duringRead)
        await #expect(throws: S3Failure.changed) { try await session.readTextVersion(earlier.id, from: history, in: page) }
        #expect(await wire.bodyVersions == (duringRead ? [Wire.earlierID] : []))
        #expect(await wire.latestLists == (duringRead ? 2 : 1))
    }

    private func connect(_ wire: Wire, accessID: String = "generated-key", generic: Bool = false)
        async throws -> (S3BucketSession, S3BucketPage, S3BucketItem) {
        let session = S3BucketSession(allowingServerChanges: false, generatedRequest: { try await wire.send($0, limit: $1) })
        let target = try S3BucketTarget(endpoint: generic ? "https://" + wire.host : "",
            bucket: "generated-bucket", prefix: "Selected+Folder", region: wire.region, service: generic ? .compatible : wire.service)
        let key = try S3AccessKey(id: accessID, secret: "generated-secret", sessionToken: "")
        let page = try await session.connect(to: target, using: key)
        return (session, page, try #require(page.items.first))
    }

    private actor Wire {
        static let currentID = "current+8/="
        static let earlierID = "earlier+5/="
        static let currentBytes = Data("Current generated text.\n".utf8)
        static let earlierBytes = Data("Earlier generated text.\n".utf8)
        private static let marker = "hide+4/="
        private static let encodedFolder = "Selected%2BFolder%2F"
        private static let encodedLeaf = "Agenda%20%2B%20r%C3%A9sum%C3%A9.txt"
        private static let encodedKey = encodedFolder + encodedLeaf
        private static let decodedKey = "Selected+Folder/Agenda + résumé.txt"
        private static let namespace = "http://s3.amazonaws.com/doc/2006-03-01/"
        private static let currentTag = #""current-tag""#
        private static let earlierTag = #""earlier-tag""#

        private let accessID: String
        private let currentStorageClass: String
        let service: S3ObjectStorageService
        let host: String
        let region: String
        private var readRefusal: ReadRefusal?
        private var historyRefusal: HistoryRefusal?
        private var latestDeletionDuringRead: Bool?
        private(set) var bodyVersions: [String] = []
        private(set) var versionLists = 0
        private(set) var latestLists = 0

        init(accessID: String = "generated-key", currentStorageClass: String = "STANDARD", service: S3ObjectStorageService = .backblaze) {
            self.accessID = accessID
            self.currentStorageClass = currentStorageClass
            self.service = service
            switch service {
            case .digitalOcean: (host, region) = ("nyc3.digitaloceanspaces.com", "nyc3")
            case .wasabi: (host, region) = ("s3.us-east-2.wasabisys.com", "us-east-2")
            default: (host, region) = ("s3.us-west-004.backblazeb2.com", "us-west-004")
            }
        }

        func refuseRead(_ refusal: ReadRefusal) { readRefusal = refusal }
        func refuseHistory(_ refusal: HistoryRefusal) { historyRefusal = refusal }
        func deleteLatest(duringRead: Bool) { latestDeletionDuringRead = duringRead }

        func send(_ request: URLRequest, limit: Int) throws -> (Int, Data, [String: String]) {
            let method = try #require(request.httpMethod)
            let url = try #require(request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) })
            let query = Dictionary(uniqueKeysWithValues: (url.queryItems ?? []).map { ($0.name, $0.value ?? "") })
            #expect(url.scheme == "https" && url.host == host)
            #expect(request.value(forHTTPHeaderField: "Authorization")?.contains("Credential=\(accessID)/") == true)
            #expect(request.httpBody == nil && (method == "GET" || method == "HEAD"))
            let isObject = url.percentEncodedPath == "/generated-bucket/Selected%2BFolder/" + Self.encodedLeaf
            let tag = query["versionId"] == Self.earlierID ? Self.earlierTag : Self.currentTag
            let expectedCondition = service != .backblaze && isObject ? tag : nil
            #expect(request.value(forHTTPHeaderField: "If-Match") == expectedCondition)
            #expect(request.value(forHTTPHeaderField: "Range") == nil
                && request.value(forHTTPHeaderField: "x-backblaze-live-read-enabled") == nil)
            #expect(request.value(forHTTPHeaderField: "Accept-Encoding") == "identity")

            switch url.percentEncodedPath {
            case "/generated-bucket" where query["versions"] == nil:
                #expect(method == "GET" && query["list-type"] == "2" && query["prefix"] == "Selected+Folder/")
                let xml = """
                <ListBucketResult xmlns="\(Self.namespace)"><Name>generated-bucket</Name>
                <Prefix>\(Self.encodedFolder)</Prefix><EncodingType>url</EncodingType><Delimiter>%2F</Delimiter><IsTruncated>false</IsTruncated>
                <Contents><Key>\(Self.encodedKey)</Key><ETag>\(Self.currentTag)</ETag><Size>\(Self.currentBytes.count)</Size></Contents>
                </ListBucketResult>
                """
                return (200, Data(xml.utf8), [:])
            case "/generated-bucket", "/generated-bucket/":
                if query["max-keys"] == "1" {
                    #expect(service == .wasabi && url.percentEncodedPath == "/generated-bucket" && method == "GET"
                        && limit == 16 << 10 && query == ["versions": "", "prefix": Self.decodedKey, "encoding-type": "url", "max-keys": "1"])
                    latestLists += 1
                    let deleted = latestDeletionDuringRead.map { !$0 || !bodyVersions.isEmpty } == true
                    let row = deleted
                        ? "<DeleteMarker><Key>\(Self.encodedKey)</Key><IsLatest>true</IsLatest><VersionId>\(Self.marker)</VersionId></DeleteMarker>"
                        : """
                        <Version><Key>\(Self.encodedKey)</Key><IsLatest>true</IsLatest><VersionId>\(Self.currentID)</VersionId>
                        <ETag>\(Self.currentTag)</ETag><Size>\(Self.currentBytes.count)</Size><StorageClass>STANDARD</StorageClass></Version>
                        """
                    let xml = """
                        <ListVersionsResult xmlns="\(Self.namespace)"><Name>generated-bucket</Name><Prefix>\(Self.encodedKey)</Prefix>
                        <EncodingType>url</EncodingType><IsTruncated>true</IsTruncated>
                        <NextKeyMarker>\(Self.encodedKey)</NextKeyMarker><NextVersionIdMarker>\(deleted ? Self.marker : Self.currentID)</NextVersionIdMarker>
                        \(row)</ListVersionsResult>
                        """
                    return (200, Data(xml.utf8), [:])
                }
                versionLists += 1
                #expect(url.percentEncodedPath == (service == .backblaze ? "/generated-bucket/" : "/generated-bucket"))
                #expect(method == "GET" && limit == S3Listing.maximumBytes && query["versions"] == "" && query.count <= 6)
                #expect(query["prefix"] == Self.decodedKey && query["encoding-type"] == "url" && query["max-keys"] == "100")
                let marker = query["version-id-marker"]
                #expect((marker == nil && query["key-marker"] == nil) || (marker == Self.marker && query["key-marker"] == Self.decodedKey))
                #expect(url.percentEncodedQuery?.contains("prefix=\(Self.encodedKey)") == true)
                if marker != nil { #expect(url.percentEncodedQuery?.contains("version-id-marker=hide%2B4%2F%3D") == true) }
                return (200, Data(versionPage(second: marker != nil).utf8), [:])
            case "/generated-bucket/Selected%2BFolder/" + Self.encodedLeaf:
                return try object(method: method, version: query["versionId"], query: url.percentEncodedQuery, limit: limit)
            default: throw S3Failure.changed
            }
        }

        private func object(method: String, version requested: String?, query: String?, limit: Int) throws -> (Int, Data, [String: String]) {
            #expect(requested == nil || requested == Self.currentID || requested == Self.earlierID)
            if requested == Self.earlierID { #expect(query == "versionId=earlier%2B5%2F%3D") }
            else if requested == Self.currentID { #expect(query == "versionId=current%2B8%2F%3D") }
            else { #expect(query == nil && method == "HEAD") }
            let earlier = requested == Self.earlierID
            let bytes = earlier ? Self.earlierBytes : Self.currentBytes
            var headers = [
                "ETag": earlier ? Self.earlierTag : Self.currentTag, "Content-Length": String(bytes.count),
                "x-amz-version-id": earlier ? Self.earlierID : Self.currentID
            ]
            if method == "HEAD" {
                #expect(limit == 0)
                if historyRefusal == .noCurrentVersion { headers["x-amz-version-id"] = nil }
                if earlier {
                    if readRefusal == .wrongPreflightVersion
                        || readRefusal == .wrongVersionAfterRead && bodyVersions.contains(Self.earlierID) {
                        headers["x-amz-version-id"] = "some-other-version"
                    }
                    if readRefusal == .liveRead { headers["x-backblaze-live-read-enabled"] = "TRUE" }
                }
                if requested == nil && readRefusal == .newLatestAfterRead && bodyVersions.contains(Self.earlierID) {
                    headers["x-amz-version-id"] = "new-current-same-tag"
                }
                return (200, Data(), headers)
            }
            let id = try #require(requested)
            #expect(limit == bytes.count)
            bodyVersions.append(id)
            if earlier {
                switch readRefusal {
                case .missingGetVersion: headers["x-amz-version-id"] = nil
                case .wrongGetTag: headers["ETag"] = #""another-tag""#
                case .wrongGetLength: headers["Content-Length"] = "1"
                case .partialGet: headers["Content-Range"] = "bytes 0-0/1"
                case .shortGetBody: return (200, bytes.dropLast(), headers)
                default: break
                }
            }
            return (200, bytes, headers)
        }

        private func versionPage(second: Bool) -> String {
            func version(_ id: String, size: Int, latest: Bool = false, storageClass: String? = nil,
                         key: String = Wire.encodedKey, tag: String = Wire.earlierTag) -> String {
                """
                <Version><Key>\(key)</Key><VersionId>\(id)</VersionId><IsLatest>\(latest)</IsLatest>
                <LastModified>2026-11-25T10:01:00Z</LastModified><Size>\(size)</Size><ETag>\(tag)</ETag>
                \(storageClass.map { "<StorageClass>\($0)</StorageClass>" } ?? "")</Version>
                """
            }
            func marker(latest: Bool) -> String {
                "<DeleteMarker><Key>\(Self.encodedKey)</Key><IsLatest>\(latest)</IsLatest><VersionId>\(Self.marker)</VersionId></DeleteMarker>"
            }
            let rows: String
            if second {
                rows = version("unfamiliar", size: 1, storageClass: "UNRECOGNIZED")
                    + version("archive-class", size: 1, storageClass: "GLACIER")
                    + version("null", size: 1, storageClass: "STANDARD")
                    + version("large", size: (16 << 20) + 1)
                    + version("prefix-sibling", size: 1, latest: true, key: Self.encodedKey + ".backup")
            } else {
                let latest = historyRefusal == .deletedCurrent
                    ? marker(latest: true)
                    : version(Self.currentID, size: Self.currentBytes.count, latest: true,
                        storageClass: currentStorageClass, tag: Self.currentTag)
                rows = latest + version(Self.earlierID, size: Self.earlierBytes.count,
                    storageClass: service == .backblaze ? nil : "STANDARD")
                    + (historyRefusal == .deletedCurrent ? "" : marker(latest: false))
            }
            let prefix = historyRefusal == .wrongListPrefix ? Self.encodedKey + ".backup" : Self.encodedKey
            let encoding = historyRefusal == .missingEncodingEcho ? "" : "<EncodingType>url</EncodingType>"
            let markerID = second ? (historyRefusal == .wrongMarkerEcho ? "unrelated" : Self.marker) : ""
            let markerEcho = second && historyRefusal == .missingMarkerEcho ? "" : "<VersionIdMarker>\(markerID)</VersionIdMarker>"
            let next = second ? "" : "<NextKeyMarker>\(Self.encodedKey)</NextKeyMarker><NextVersionIdMarker>\(Self.marker)</NextVersionIdMarker>"
            return """
            <ListVersionsResult xmlns="\(Self.namespace)"><Name>generated-bucket</Name><Prefix>\(prefix)</Prefix>\(encoding)
            <KeyMarker>\(second ? Self.encodedKey : "")</KeyMarker>\(markerEcho)
            <IsTruncated>\(!second)</IsTruncated>\(next)\(rows)</ListVersionsResult>
            """
        }
    }
}
#endif
