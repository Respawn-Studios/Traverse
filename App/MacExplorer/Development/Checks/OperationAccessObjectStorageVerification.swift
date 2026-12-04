#if DEBUG
import AppKit
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import CloudStorage
import CryptoKit
import Darwin
import Foundation
@_spi(ApplicationOwnership) import ExplorerCore
@_spi(ApplicationOwnership) @_spi(ArchiveProduction) @testable import FileOperations
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import LocalStorage
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import NetworkStorage

extension OperationAccessRecoveryVerification {
    static func verifyS3NameSearch(in browser: BrowserViewController) async throws {
        let bucket = "generated-traverse-bucket", count = GeneratedProviderBodyReads()
        let session = S3BucketSession(generatedRequest: { request, _ in
            guard request.httpMethod == "GET", request.httpBody == nil, let url = request.url,
                  let route = URLComponents(url: url, resolvingAgainstBaseURL: false), route.path == "/" + bucket,
                  let arguments = route.queryItems else { throw S3Failure.changed }
            let query = Dictionary(uniqueKeysWithValues: arguments.map { ($0.name, $0.value ?? "") })
            guard query["list-type"] == "2", query["max-keys"] == "100", query["encoding-type"] == "url",
                  query["continuation-token"] == nil, let prefix = query["prefix"] else { throw S3Failure.changed }
            await count.record()
            let requests = await count.count
            let delimiter = query["delimiter"] == "/" ? "<Delimiter>%2F</Delimiter>" : ""
            func object(_ name: String, changed: Bool = false) -> String {
                """
                <Contents><Key>\(name)</Key><Size>8</Size><ETag>"\(changed ? "changed" : "generated")"</ETag>
                <LastModified>2026-11-26T00:00:00Z</LastModified></Contents>
                """
            }
            let items = switch (prefix, query["delimiter"]) {
            case ("Chosen/", "/"): "<CommonPrefixes><Prefix>Chosen%2FNorth%2F</Prefix></CommonPrefixes>"
            case ("Chosen/", nil): object("Chosen%2FNorth%2FReport.txt") + object("Chosen%2FNorth%2FOther.txt")
            case ("Chosen/North/", "/"): object("Chosen%2FNorth%2FReport.txt", changed: requests == 3) + object("Chosen%2FNorth%2FOther.txt")
            default: throw S3Failure.changed
            }
            let document = """
                <ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Name>\(bucket)</Name>
                <Prefix>\(prefix)</Prefix>\(delimiter)<EncodingType>url</EncodingType><IsTruncated>false</IsTruncated>
                \(items)</ListBucketResult>
                """
            return (200, Data(document.utf8), [:])
        })
        let target = try S3BucketTarget(endpoint: "", bucket: bucket, prefix: "Chosen", region: "us-east-1", service: .amazon)
        let key = try S3AccessKey(id: "generated-access", secret: "generated-secret", sessionToken: "")
        let start = try await session.connect(to: target, using: key)
        let previousTab = browser.activeID
        try require(ApplicationS3Bucket.shared.installGenerated(session, page: start, in: browser), "Amazon S3 search fixture did not open")
        guard let owner = browser.currentS3BucketTab else { throw Failure.invalid }
        let id = browser.activeID, previousPrompt = browser.operationNamePrompt
        defer { browser.operationNamePrompt = previousPrompt }
        browser.focusBrowserContent()
        let command = #selector(BrowserViewController.findNamesInS3(_:))
        guard let action = BrowserMenus.commandItem(command, in: BrowserMenus.menu(.go, target: browser)) else { throw Failure.missingButton }
        try require(browser.validateMenuItem(action), "Amazon S3 did not expose the Find by Name command")
        browser.operationNamePrompt = { _, _ in nil }
        try require(NSApp.sendAction(command, to: browser, from: action), "Amazon S3 search did not dispatch")
        try await wait("Cancel Amazon S3 name search") { !owner.isLoading }
        try require(await count.count == 1, "Cancel made a new Amazon S3 request")

        browser.operationNamePrompt = { title, _ in title == "Find by Name in Amazon S3" ? "rEPORT" : nil }
        try require(NSApp.sendAction(command, to: browser, from: action), "Amazon S3 filename search did not dispatch")
        try await wait("Amazon S3 name search results") { owner.page?.folder.nameSearch == "rEPORT" && !owner.isLoading }
        owner.listing.selectSourceIndex(0)
        try require(owner.page?.items.map(\.name) == ["Report.txt"] && owner.page?.items.first?.containingPath == "Chosen/North"
            && browser.statusContextButton.title == "Back to Folder" && owner.canOpenSelection && !owner.canFindNames
            && !owner.canDownload && !owner.canEditLocalCopy && !owner.canUploadFile && !owner.canBrowseVersions
            && owner.table.contextMenuProvider?()?.item(withTitle: "Show in Folder") != nil,
            "Amazon S3 search did not isolate the metadata-only results")
        let objectAddress = #selector(BrowserViewController.copyS3ObjectAddress(_:))
        guard let copy = BrowserMenus.commandItem(objectAddress, in: BrowserMenus.menu(.go, target: browser)),
              browser.validateMenuItem(copy), NSApp.sendAction(objectAddress, to: browser, from: copy)
        else { throw Failure.missingButton }
        try require(await count.count == 2
            && browser.transferPasteboard.string(forType: .string) == "s3://\(bucket)/Chosen/North/Report.txt",
            "The result address made another request or changed the key")
        let searchPage = owner.page?.id
        let openFolder = #selector(BrowserViewController.openS3FolderInNewTab(_:))
        guard let folderItem = BrowserMenus.commandItem(openFolder, in: BrowserMenus.menu(.file, target: browser)),
              browser.validateMenuItem(folderItem), folderItem.title == "Show in Folder in New Tab",
              owner.table.contextMenuProvider?()?.item(withTitle: folderItem.title) != nil else { throw Failure.missingButton }
        let tabs = browser.tabs.count
        try require(NSApp.sendAction(openFolder, to: browser, from: folderItem), "The containing-folder tab was not dispatched")
        try await wait("Refuse a changed S3 result") { !owner.isLoading }
        try require(await count.count == 3 && browser.tabs.count == tabs && owner.page?.id == searchPage,
            "A changed listing opened a folder or disturbed the filename search")
        try require(NSApp.sendAction(openFolder, to: browser, from: folderItem), "The checked result did not reopen")
        try await wait("Select the search result in its new S3 tab") {
            guard browser.activeID != id, let branch = browser.currentS3BucketTab, branch !== owner,
                  let listing = branch.page, let selected = branch.listing.selectedSourceIndex else { return false }
            return listing.prefix == "Chosen/North/" && listing.items[selected].name == "Report.txt"
        }
        try require(await count.count == 4 && owner.page?.id == searchPage && browser.tabs.count == tabs + 1,
            "The new folder requested more data or replaced the original search")
        browser.closeTab(id: browser.activeID)
        try await wait("Return to the S3 query in its original tab") {
            browser.activeID == id && owner.page?.folder.nameSearch == "rEPORT" && !owner.isLoading
        }
        try require(await count.count == 5 && owner.page?.items.map(\.name) == ["Report.txt"],
            "Returning to the original tab did not refresh the same query")
        owner.listing.selectSourceIndex(0)
        browser.openSelection(nil)
        try await wait("Show the checked Amazon S3 containing folder") {
            !owner.isLoading && owner.page?.prefix == "Chosen/North/" && owner.listing.selectedSourceIndex != nil
        }
        guard let selected = owner.listing.selectedSourceIndex, let displayed = owner.page else { throw Failure.invalid }
        let containingReads = await count.count
        try require(owner.canDownload && displayed.items[selected].name == "Report.txt" && containingReads == 6,
            "Amazon S3 opened a different folder or object")
        browser.goBack(nil)
        try await wait("Back to the Amazon S3 search") { owner.page?.folder.nameSearch == "rEPORT" && !owner.isLoading }
        try require(await count.count == 7, "Going Back did not reload the original filename search")
        browser.closeTab(id: id)
        await ApplicationS3Bucket.shared.closeAndDrain()
        try require(browser.activeID == previousTab && !ApplicationS3Bucket.shared.hasManagedSession, "The search tab did not drain")
    }

    private actor GeneratedS3EarlierCopy {
        private let bytes: Data
        private let tag = "\"checked-copy\""
        private let markerHeader = "x-amz-meta-traverse-publication"
        private var marker: String?
        private var invalidating = false
        private var versionHeads = 0
        private(set) var outcomeReads = 0
        private(set) var writes = 0
        let name = "Recovered.txt"

        init(bytes: Data) { self.bytes = bytes }

        func invalidateFinalVersionHead(_ shouldInvalidate: Bool) {
            invalidating = shouldInvalidate
            versionHeads = 0
        }

        func earlierVersion(basedOn method: String) -> String {
            if method == "HEAD" { versionHeads += 1 }
            return invalidating && versionHeads >= 3 ? "changed-earlier" : "earlier"
        }

        var row: String {
            marker == nil ? "" : "<Contents><Key>Reviewed%2F\(name)</Key><Size>\(bytes.count)</Size><ETag>\(tag)</ETag></Contents>"
        }

        func send(_ request: URLRequest, maximum: Int) throws -> (Int, Data, [String: String]) {
            if request.httpMethod == "PUT" {
                guard marker == nil, request.httpBody == bytes, maximum == 0,
                      request.value(forHTTPHeaderField: "If-None-Match") == "*",
                      request.value(forHTTPHeaderField: "x-amz-copy-source") == nil,
                      request.value(forHTTPHeaderField: "x-amz-checksum-sha256") == Data(SHA256.hash(data: bytes)).base64EncodedString(),
                      let offered = request.value(forHTTPHeaderField: markerHeader), UUID(uuidString: offered) != nil
                else { throw S3Failure.changed }
                marker = offered
                writes += 1
                return (200, Data(), ["ETag": tag, "x-amz-version-id": "new-copy"])
            }
            guard let marker, request.httpBody == nil, request.value(forHTTPHeaderField: "If-Match") == tag
            else { throw S3Failure.changed }
            let headers = ["ETag": tag, "Content-Length": String(bytes.count), "x-amz-version-id": "new-copy", markerHeader: marker]
            if request.httpMethod == "HEAD", maximum == 0 { return (200, Data(), headers) }
            guard request.httpMethod == "GET", maximum == bytes.count else { throw S3Failure.changed }
            outcomeReads += 1
            return (200, bytes, headers)
        }
    }

    static func verifyS3Versions(in browser: BrowserViewController, root: URL, large: Bool = false,
                                         copying: Bool = false, grouped: Bool = false) async throws {
        let current = large ? Data(repeating: 0x5f, count: (16 << 20) + 3) : Data("Current generated S3 snapshot.\n".utf8)
        let earlier = large ? Data(repeating: 0x60, count: (16 << 20) + 5) : Data("Earlier generated S3 snapshot.\n".utf8)
        let note = "Note.txt", small = Data("A second selected S3 object.\n".utf8)
        let historicalReads = GeneratedProviderBodyReads()
        let currentReads = GeneratedProviderBodyReads()
        let bucket = "generated-traverse-bucket", key = "Reviewed/History.txt", encodedKey = "Reviewed%2FHistory.txt"
        let tag = "\"checked-version\""
        let copy = GeneratedS3EarlierCopy(bytes: earlier)
        let session = S3BucketSession(allowingServerChanges: copying, generatedRequest: { request, maximum in
            guard let parts = request.url.flatMap({ URLComponents(url: $0, resolvingAgainstBaseURL: false) }),
                  parts.host == "s3.us-east-1.amazonaws.com", let method = request.httpMethod else { throw S3Failure.changed }
            let query = parts.queryItems ?? []
            if copying, parts.path == "/" + bucket + "/Reviewed/" + copy.name {
                guard query.isEmpty, request.value(forHTTPHeaderField: "x-amz-expected-bucket-owner") == "000000000001"
                else { throw S3Failure.changed }
                return try await copy.send(request, maximum: maximum)
            }
            guard request.httpBody == nil, ["HEAD", "GET"].contains(method) else { throw S3Failure.changed }
            if parts.path == "/" + bucket, method == "GET" {
                let listing: String
                if query.contains(.init(name: "versions", value: "")) {
                    guard query.contains(.init(name: "prefix", value: key)) else { throw S3Failure.changed }
                    func row(_ version: String, isLatest: Bool, size: Int, storage: String = "STANDARD") -> String {
                        "<Version><Key>\(encodedKey)</Key><VersionId>\(version)</VersionId><IsLatest>\(isLatest)</IsLatest><LastModified>2026-11-24T10:00:00.000Z</LastModified><ETag>\(tag)</ETag><Size>\(size)</Size><StorageClass>\(storage)</StorageClass></Version>"
                    }
                    let archive = large || copying || grouped ? "" : row("archived", isLatest: false, size: 17, storage: "GLACIER")
                    listing = """
                    <ListVersionsResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Name>\(bucket)</Name>
                    <Prefix>\(encodedKey)</Prefix><EncodingType>url</EncodingType><IsTruncated>false</IsTruncated>
                    \(row("current", isLatest: true, size: current.count))\(row("earlier", isLatest: false, size: earlier.count))\(archive)</ListVersionsResult>
                    """
                } else {
                    let added = if grouped {
                        "<Contents><Key>Reviewed%2F\(note)</Key><ETag>\(tag)</ETag><Size>\(small.count)</Size></Contents>"
                    } else if copying { await copy.row }
                    else { "" }
                    listing = """
                    <ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Name>\(bucket)</Name>
                    <Prefix>Reviewed%2F</Prefix><Delimiter>%2F</Delimiter><EncodingType>url</EncodingType><IsTruncated>false</IsTruncated>
                    <Contents><Key>\(encodedKey)</Key><ETag>\(tag)</ETag><Size>\(current.count)</Size></Contents>\(added)</ListBucketResult>
                    """
                }
                return (200, Data(listing.utf8), [:])
            }
            let old = query == [.init(name: "versionId", value: "earlier")]
            let second = grouped && query.isEmpty && parts.path == "/" + bucket + "/Reviewed/" + note
            guard (parts.path == "/" + bucket + "/" + key && (query.isEmpty || old)) || second,
                  request.value(forHTTPHeaderField: "If-Match") == tag,
                  request.value(forHTTPHeaderField: "Accept-Encoding") == "identity" else { throw S3Failure.changed }
            let body = second ? small : old ? earlier : current
            guard maximum == (method == "GET" ? body.count : 0) else { throw S3Failure.changed }
            if method == "GET" {
                if old { await historicalReads.record() }
                else { await currentReads.record() }
            }
            let version = second ? "second" : old ? await copy.earlierVersion(basedOn: method) : "current"
            return (200, method == "GET" ? body : Data(), ["ETag": tag, "Content-Length": String(body.count),
                "x-amz-version-id": version])
        })
        let target = try S3BucketTarget(endpoint: "", bucket: bucket, prefix: "Reviewed", region: "us-east-1",
            expectedBucketOwner: copying ? "000000000001" : nil, service: .amazon)
        let access = try S3AccessKey(id: "generated-access", secret: "generated-secret", sessionToken: "")
        let page = try await session.connect(to: target, using: access)
        try require(ApplicationS3Bucket.shared.installGenerated(session, page: page, in: browser), "Versioned S3 bucket did not open")
        let tab = browser.activeID
        guard let owner = browser.currentS3BucketTab else { throw Failure.invalid }
        if grouped {
            owner.table.selectRowIndexes(IndexSet(integersIn: 0..<2), byExtendingSelection: false)
            let beforeStaging = await currentReads.count
            try require(owner.table.numberOfSelectedRows == 2 && !owner.canDownload && beforeStaging == 0,
                "The large S3 selection could start without private staging")
            let state = root.appendingPathComponent("private-s3-download", isDirectory: true)
            try await PrivateStateDirectory(directory: state).prepare()
            owner.downloadStagingForVerification = state
            try require(owner.canDownload && owner.table.contextMenuProvider?()?.item(withTitle: "Download Selected Files…") != nil,
                "The large S3 selection lacked a download action")
            try await verifyProviderCopyToLocalPane(in: browser, root: root, name: "History.txt", contents: current,
                additional: [(note, small)], readCount: { await currentReads.count }) { !owner.isLoading }
            let names = try FileManager.default.contentsOfDirectory(atPath: state.appendingPathComponent("s3-download-staging").path).sorted()
            try require(await currentReads.count == 2 && names == [".record-lock", ".traverse-s3-download-v1"],
                "The checked S3 selection repeated a file read or retained a named stage")
            browser.closeTab(id: tab)
            await ApplicationS3Bucket.shared.closeAndDrain()
            return
        }
        if copying {
            try await verifyS3VersionCopy(in: browser, root: root, owner: owner, copy: copy, historicalReads: historicalReads,
                currentReads: currentReads)
            browser.closeTab(id: tab)
            await ApplicationS3Bucket.shared.closeAndDrain()
            return
        }
        let action = #selector(BrowserViewController.showS3VersionHistory(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let item = BrowserMenus.commandItem(action, in: menu) else { throw Failure.missingButton }
        try require(!browser.validateMenuItem(item), "S3 Version History did not require a selected object")
        owner.listing.selectSourceIndex(0)
        if large {
            let state = root.appendingPathComponent("private-s3-download", isDirectory: true)
            try await PrivateStateDirectory(directory: state).prepare()
            try await verifyS3CurrentDownload(in: browser, root: root, owner: owner, state: state, bytes: current, reads: currentReads)
        } else {
            var chose = false
            owner.versionChoiceForVerification = { report, view in
                guard report.entries.count == 2, !report.isIncomplete, report.glacierArchiveCount == 1,
                      let row = report.entries.first(where: \.canReadText), row.storageClass == .standard,
                      let archive = report.entries.first(where: { $0.storageClass == .glacierFlexibleRetrieval }),
                      !archive.canDownload, let table = UIVerification.viewTree(from: view).compactMap({ $0 as? NSTableView }).first
                else { return nil }
                let showsArchive = (0..<table.numberOfRows).contains { index in
                    guard let cell = table.view(atColumn: 0, row: index, makeIfNecessary: true) else { return false }
                    return UIVerification.viewTree(from: cell).contains { view in
                        (view as? NSTextField)?.stringValue.contains("Glacier Flexible Retrieval") == true
                    }
                }
                guard showsArchive else { return nil }
                chose = true
                return .init(id: row.id, action: .compare)
            }
            try require(browser.validateMenuItem(item) && NSApp.sendAction(action, to: browser, from: item), "S3 Version History did not dispatch")
            try await wait("S3 earlier and current comparison") { !owner.isLoading && owner.verifiedComparison?.changes.isEmpty == false }
            try require(chose && owner.notice == "Opened the saved and current S3 versions."
                && browser.statusContextMetrics.stringValue == "2 earlier versions shown · 1 in Glacier archive storage",
                "S3 did not show the selected comparison and archive count")
            try require(await historicalReads.count == 1, "The comparison retrieved more than one historical body")
            owner.table.deselectAll(nil)
            try require(browser.statusContextMetrics.isHidden, "S3 version count survived deselection")
            owner.listing.selectSourceIndex(0)
        }
        defer { owner.versionChoiceForVerification = nil }
        owner.versionChoiceForVerification = { report, view in
            guard let row = report.entries.first(where: \.canDownload), row.requiresDownloadStaging == large else { return nil }
            return choosesCloudVersionDownload(row.id, in: view)
        }
        try await verifyCloudVersionDownload(in: browser, root: root, action: action, bytes: earlier, reads: historicalReads,
            page: { owner.page?.id }, settled: { !owner.isLoading }, status: { owner.notice }) { owner.versionDownloadDestinationForVerification = $0 }
        browser.closeTab(id: tab)
        await ApplicationS3Bucket.shared.closeAndDrain()
    }

    static func verifyS3BucketVersioning(in browser: BrowserViewController) async throws {
        let reads = GeneratedProviderBodyReads(), tagReads = GeneratedProviderBodyReads(), checkedHeads = GeneratedProviderBodyReads()
        let accessReads = GeneratedProviderBodyReads(), encryptionReads = GeneratedProviderBodyReads(), lifecycleReads = GeneratedProviderBodyReads()
        let defaultLockReads = GeneratedProviderBodyReads()
        let session = S3BucketSession(allowingServerChanges: false, generatedRequest: { request, maximum in
            guard let url = request.url.flatMap({ URLComponents(url: $0, resolvingAgainstBaseURL: false) }),
                  url.host == "s3.us-east-1.amazonaws.com", request.httpBody == nil else { throw S3Failure.changed }
            let query = url.queryItems ?? []
            if url.path == "/generated-bucket/Archive.txt" {
                if request.httpMethod == "HEAD", maximum == 0, query.isEmpty,
                   request.value(forHTTPHeaderField: "If-Match") == "\"listed\"" {
                    await checkedHeads.record()
                    return (200, Data(), ["Content-Length": "8", "ETag": "\"listed\"", "x-amz-version-id": "one-version",
                        "x-amz-object-lock-mode": "COMPLIANCE", "x-amz-object-lock-legal-hold": "ON",
                        "x-amz-expiration": #"expiry-date="Fri, 05 Jul 2030 00:00:00 GMT", rule-id="hidden%20rule""#,
                        "x-amz-replication-status": "PENDING"])
                }
                guard request.httpMethod == "GET", maximum == 32 << 10,
                      query == [.init(name: "tagging", value: ""), .init(name: "versionId", value: "one-version")]
                else { throw S3Failure.changed }
                await tagReads.record()
                let tags = """
                    <Tagging xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><TagSet>
                    <Tag><Key>Project</Key><Value>Example</Value></Tag></TagSet></Tagging>
                    """
                return (200, Data(tags.utf8), ["x-amz-version-id": "one-version"])
            }
            guard url.path == "/generated-bucket", request.httpMethod == "GET" else { throw S3Failure.changed }
            if query == [.init(name: "versioning", value: "")], maximum == 4_096 {
                await reads.record()
                let configuration = """
                    <VersioningConfiguration xmlns="http://s3.amazonaws.com/doc/2006-03-01/">
                    <Status>Suspended</Status><MfaDelete>Enabled</MfaDelete></VersioningConfiguration>
                    """
                return (200, Data(configuration.utf8), [:])
            }
            if query == [.init(name: "publicAccessBlock", value: "")], maximum == 4_096 {
                await accessReads.record()
                let configuration = """
                    <PublicAccessBlockConfiguration><BlockPublicAcls>TRUE</BlockPublicAcls>
                    <IgnorePublicAcls>FALSE</IgnorePublicAcls><BlockPublicPolicy>TRUE</BlockPublicPolicy>
                    <RestrictPublicBuckets>FALSE</RestrictPublicBuckets></PublicAccessBlockConfiguration>
                    """
                return await accessReads.count == 1 ? (200, Data(configuration.utf8), [:]) : (403, Data(), [:])
            }
            if query == [.init(name: "encryption", value: "")], maximum == 4_096 {
                await encryptionReads.record()
                let configuration = """
                    <ServerSideEncryptionConfiguration xmlns="http://s3.amazonaws.com/doc/2006-03-01/">
                    <Rule><ApplyServerSideEncryptionByDefault><SSEAlgorithm>aws:kms</SSEAlgorithm><KMSKeyID>generated-key-alias</KMSKeyID>
                    </ApplyServerSideEncryptionByDefault><BucketKeyEnabled>true</BucketKeyEnabled>
                    <BlockedEncryptionTypes><EncryptionType>SSE-C</EncryptionType></BlockedEncryptionTypes></Rule>
                    </ServerSideEncryptionConfiguration>
                    """
                return await encryptionReads.count == 1 ? (200, Data(configuration.utf8), [:]) : (404, Data(), [:])
            }
            if query == [.init(name: "lifecycle", value: "")], maximum == 512 << 10 {
                await lifecycleReads.record()
                let configuration = """
                    <LifecycleConfiguration xmlns="http://s3.amazonaws.com/doc/2006-03-01/">
                    <Rule><ID>private-identifier</ID><Filter><Prefix>Example/</Prefix></Filter><Status>Enabled</Status>
                    <Expiration><Days>90</Days></Expiration></Rule>
                    <Rule><Filter/><Status>Disabled</Status>
                    <NoncurrentVersionExpiration><NoncurrentDays>30</NoncurrentDays></NoncurrentVersionExpiration></Rule>
                    </LifecycleConfiguration>
                    """
                return await lifecycleReads.count == 1 ? (200, Data(configuration.utf8), [:]) : (404, Data(), [:])
            }
            if query == [.init(name: "object-lock", value: "")], maximum == 4_096 {
                await defaultLockReads.record()
                let configuration = """
                    <ObjectLockConfiguration xmlns="http://s3.amazonaws.com/doc/2006-03-01/">
                    <ObjectLockEnabled>Enabled</ObjectLockEnabled><Rule><DefaultRetention>
                    <Mode>GOVERNANCE</Mode><Days>30</Days><DefaultEventHold><Years>1</Years></DefaultEventHold>
                    </DefaultRetention></Rule></ObjectLockConfiguration>
                    """
                return await defaultLockReads.count == 1 ? (200, Data(configuration.utf8), [:]) : (404, Data(), [:])
            }
            guard query.contains(.init(name: "list-type", value: "2")), query.contains(.init(name: "prefix", value: ""))
            else { throw S3Failure.changed }
            let listing = """
                <ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Name>generated-bucket</Name>
                <Prefix/><Delimiter>%2F</Delimiter><EncodingType>url</EncodingType>
                <IsTruncated>false</IsTruncated><Contents><Key>Archive.txt</Key><Size>8</Size><ETag>"listed"</ETag>
                <StorageClass>GLACIER</StorageClass></Contents></ListBucketResult>
                """
            return (200, Data(listing.utf8), [:])
        })
        let target = try S3BucketTarget(endpoint: "", bucket: "generated-bucket", prefix: "", region: "us-east-1", service: .amazon)
        let access = try S3AccessKey(id: "generated-access", secret: "generated-secret", sessionToken: "")
        let page = try await session.connect(to: target, using: access)
        try require(ApplicationS3Bucket.shared.installGenerated(session, page: page, in: browser), "Open the generated Amazon S3 root")
        let tab = browser.activeID
        let action = #selector(BrowserViewController.checkS3BucketVersioning(_:))
        let menu = BrowserMenus.menu(.go, target: browser)
        guard let owner = browser.currentS3BucketTab, let item = BrowserMenus.commandItem(action, in: menu) else { throw Failure.missingButton }
        var alert: NSAlert?
        owner.metadataAlertForVerification = { alert = $0 }
        defer { owner.metadataAlertForVerification = nil }
        let initialReads = await reads.count
        try require(initialReads == 0 && browser.validateMenuItem(item) && browser.statusContextButton.title == "Check Versioning",
            "The S3 bucket root did not offer the explicit read-only footer check")
        try require(NSApp.sendAction(action, to: browser, from: item), "Dispatch the checked Versioning read from the native menu")
        try await wait("Show the checked S3 Versioning state") {
            !owner.isLoading && owner.notice == "S3 Versioning is suspended · MFA Delete enabled"
        }
        let completedReads = await reads.count
        try require(completedReads == 1 && owner.page?.id == page.id
            && browser.statusContext.stringValue.contains("Versioning suspended"), "The S3 footer did not retain the exact bucket state")
        let bucketAccessAction = #selector(BrowserViewController.checkS3BucketPublicAccess(_:))
        guard let bucketAccess = BrowserMenus.commandItem(bucketAccessAction, in: menu) else { throw Failure.missingButton }
        try require(await accessReads.count == 0 && browser.validateMenuItem(bucketAccess)
            && browser.statusContextButton.title == "Block Public Access…", "Bucket access settings should require an explicit check")
        try require(NSApp.sendAction(bucketAccessAction, to: browser, from: bucketAccess), "Check the exact S3 bucket’s access settings")
        try await wait("Show reported bucket-level access settings") { !owner.isLoading && alert != nil }
        let accessText = alert?.informativeText ?? ""
        try require(await accessReads.count == 1 && owner.page?.id == page.id && alert?.messageText == "Amazon S3 Block Public Access"
            && accessText.contains("Ignore public ACLs · Off") && accessText.contains("Block new public bucket policies · On")
            && accessText.contains("AWS also applies account and organization settings.")
            && browser.statusContext.stringValue.contains("Block Public Access 2/4"),
            "The reported flags or their distinction from effective public access were lost")
        alert = nil
        let encryptionAction = #selector(BrowserViewController.checkS3BucketEncryption(_:))
        guard let encryption = BrowserMenus.commandItem(encryptionAction, in: menu) else { throw Failure.missingButton }
        try require(await encryptionReads.count == 0 && browser.validateMenuItem(encryption)
            && NSApp.sendAction(encryptionAction, to: browser, from: encryption), "Default encryption must be an explicit bucket read")
        try await wait("Show the bucket’s reported default encryption") { !owner.isLoading && alert != nil }
        let encryptionText = alert?.informativeText ?? ""
        try require(await encryptionReads.count == 1 && alert?.messageText == "Amazon S3 Default Encryption"
            && encryptionText.contains("S3 Bucket Key · On") && encryptionText.contains("customer-provided keys · Blocked")
            && !encryptionText.contains("generated-key-alias") && browser.statusContext.stringValue.contains("Default SSE-KMS"),
            "The bucket encryption check did not retain exact fields without the key identifier")
        alert = nil
        let lifecycleAction = #selector(BrowserViewController.checkS3BucketLifecycle(_:))
        guard let lifecycle = BrowserMenus.commandItem(lifecycleAction, in: menu) else { throw Failure.missingButton }
        try require(await lifecycleReads.count == 0 && browser.validateMenuItem(lifecycle)
            && NSApp.sendAction(lifecycleAction, to: browser, from: lifecycle), "Lifecycle settings should require an explicit read")
        try await wait("Show the bucket lifecycle summary") { !owner.isLoading && alert != nil }
        let lifecycleText = alert?.informativeText ?? ""
        try require(await lifecycleReads.count == 1 && alert?.messageText == "Amazon S3 Lifecycle Rules"
            && lifecycleText.contains("1 enabled · 1 disabled") && lifecycleText.contains("Expire current objects · 1")
            && !lifecycleText.contains("private-identifier") && !lifecycleText.contains("Expire earlier versions")
            && browser.statusContext.stringValue.contains("1 enabled lifecycle rule"),
            "The lifecycle summary did not retain the enabled filters and actions without private rule values")
        alert = nil
        let defaultLockAction = #selector(BrowserViewController.checkS3BucketObjectLock(_:))
        guard let defaultLock = BrowserMenus.commandItem(defaultLockAction, in: menu) else { throw Failure.missingButton }
        try require(await defaultLockReads.count == 0 && browser.validateMenuItem(defaultLock)
            && NSApp.sendAction(defaultLockAction, to: browser, from: defaultLock), "Default retention should require an explicit bucket read")
        try await wait("Show the checked bucket Object Lock defaults") { !owner.isLoading && alert != nil }
        let defaultLockText = alert?.informativeText ?? ""
        try require(await defaultLockReads.count == 1 && alert?.messageText == "Amazon S3 Object Lock Defaults"
            && defaultLockText.contains("Governance for 30 days") && defaultLockText.contains("Default event hold · 1 year")
            && defaultLockText.contains("new object versions") && browser.statusContext.stringValue.contains("Default retention · 30 days"),
            "The root-specific default retention or the separate event hold was missing")
        alert = nil
        let tagAction = #selector(BrowserViewController.showS3ObjectTags(_:))
        let lockAction = #selector(BrowserViewController.showS3ObjectLockStatus(_:))
        let objectMenu = BrowserMenus.menu(.file, target: browser)
        guard let tagItem = BrowserMenus.commandItem(tagAction, in: objectMenu),
              let lockItem = BrowserMenus.commandItem(lockAction, in: objectMenu) else { throw Failure.missingButton }
        try require(!browser.validateMenuItem(tagItem) && !browser.validateMenuItem(lockItem), "Object metadata was offered without a selected item")
        owner.listing.selectSourceIndex(0)
        try require(browser.validateMenuItem(tagItem) && NSApp.sendAction(tagAction, to: browser, from: tagItem),
            "Object Tags did not dispatch for the selected archived object")
        try await wait("Show the checked object's tags") { !owner.isLoading && alert != nil }
        let text = (alert?.accessoryView as? NSScrollView)?.documentView as? NSTextView
        let (tags, heads) = await (tagReads.count, checkedHeads.count)
        try require(alert?.messageText == "Amazon S3 Object Tags" && text?.string == "Project\nExample"
            && text?.isEditable == false && tags == 1 && heads == 2 && owner.page?.id == page.id,
            "Object Tags did not show the exact checked metadata-only result")
        alert = nil
        try require(browser.validateMenuItem(lockItem) && NSApp.sendAction(lockAction, to: browser, from: lockItem),
            "Object Lock Status did not dispatch for the selected archived object")
        try await wait("Show the checked Object Lock status") { !owner.isLoading && alert != nil }
        let facts = alert?.informativeText ?? ""
        let (finalTags, finalHeads) = await (tagReads.count, checkedHeads.count)
        try require(alert?.messageText == "Amazon S3 Object Lock" && facts.contains("Retention mode · Compliance")
            && facts.contains("Legal hold · On") && facts.contains("Event hold · Unreported")
            && facts.contains("Replication · Pending") && facts.contains("Lifecycle expiry")
            && !facts.contains("hidden%20rule") && browser.status.stringValue.contains("Lifecycle expiry")
            && finalTags == 1 && finalHeads == 3 && owner.page?.id == page.id,
            "Object Lock did not show the checked protection and lifecycle fields from one HEAD")
        owner.refresh()
        try await wait("Refresh without requesting bucket settings again") { !owner.isLoading && owner.page?.id != page.id }
        let refreshedReads = await reads.count
        try require(refreshedReads == 1 && browser.statusContext.stringValue.contains("Versioning suspended")
            && browser.connectionIndicator.displayedDetailsForVerification.contains("Last checked · Versioning suspended · MFA Delete enabled")
            && !browser.status.stringValue.contains("Lifecycle expiry"),
            "Refreshing the bucket disturbed its last checked versioning observation")
        try require(await accessReads.count == 1 && browser.statusContext.stringValue.contains("Block Public Access 2/4"),
            "Refreshing the bucket reread or lost the previous Block Public Access flags")
        try require(await encryptionReads.count == 1 && browser.statusContext.stringValue.contains("Default SSE-KMS"),
            "Refreshing the bucket reread or lost the previous default encryption")
        try require(await lifecycleReads.count == 1 && browser.statusContext.stringValue.contains("1 enabled lifecycle rule"),
            "Refreshing the bucket reread or lost the previous lifecycle summary")
        try require(await defaultLockReads.count == 1 && browser.statusContext.stringValue.contains("Default retention · 30 days"),
            "Refreshing the same bucket lost or reread its checked Object Lock defaults")
        alert = nil
        try require(NSApp.sendAction(defaultLockAction, to: browser, from: defaultLock), "Recheck Object Lock defaults from the same root")
        try await wait("Report unavailable Object Lock defaults") { !owner.isLoading && owner.notice == S3Failure.bucketObjectLockNotReported.userMessage }
        try require(await defaultLockReads.count == 2 && alert == nil && !browser.statusContext.stringValue.contains("Default retention"),
            "An unavailable bucket reply retained old retention settings")
        alert = nil
        try require(NSApp.sendAction(lifecycleAction, to: browser, from: lifecycle), "Recheck lifecycle from its exact bucket")
        try await wait("Show unavailable bucket lifecycle rules") { !owner.isLoading && owner.notice == S3Failure.bucketLifecycleNotReported.userMessage }
        try require(await lifecycleReads.count == 2 && alert == nil
            && !browser.statusContext.stringValue.contains("enabled lifecycle rule"), "An unavailable reply kept the earlier rule count")
        alert = nil
        try require(NSApp.sendAction(encryptionAction, to: browser, from: encryption), "Recheck bucket encryption from its root")
        try await wait("Show unavailable bucket encryption") { !owner.isLoading && owner.notice == S3Failure.bucketEncryptionNotReported.userMessage }
        try require(await encryptionReads.count == 2 && alert == nil && !browser.statusContext.stringValue.contains("Default SSE-KMS"),
            "An unreported response left a confirmed encryption caption")
        alert = nil
        try require(NSApp.sendAction(bucketAccessAction, to: browser, from: bucketAccess), "Check the bucket again")
        try await wait("Show read permission denial") { !owner.isLoading && owner.notice == S3Failure.accessDenied.userMessage }
        try require(await accessReads.count == 2 && alert == nil && !browser.statusContext.stringValue.contains("Block Public Access 2/4"),
            "An AWS access refusal was treated as verified access settings")
        browser.closeTab(id: tab)
        await ApplicationS3Bucket.shared.closeAndDrain()
    }

    static func verifyS3DeletedObjects(in browser: BrowserViewController, root: URL, large: Bool) async throws {
        let data = large ? Data(repeating: 53, count: (16 << 20) + 3) : Data("Generated earlier object content.\n".utf8)
        let reads = GeneratedProviderBodyReads()
        let copy = GeneratedS3EarlierCopy(bytes: data)
        let bucket = "generated-bucket", encoded = "Reviewed%2FDeleted.txt", tag = "\"earlier-object\""
        let session = S3BucketSession(allowingServerChanges: !large, generatedRequest: { request, maximum in
            guard let address = request.url.flatMap({ URLComponents(url: $0, resolvingAgainstBaseURL: false) }),
                  address.host == "s3.us-east-1.amazonaws.com" else { throw S3Failure.changed }
            let query = Dictionary(uniqueKeysWithValues: (address.queryItems ?? []).map { ($0.name, $0.value ?? "") })
            if address.path == "/\(bucket)/Reviewed/" + copy.name {
                guard query.isEmpty, request.value(forHTTPHeaderField: "x-amz-expected-bucket-owner") == "000000000001"
                else { throw S3Failure.changed }
                return try await copy.send(request, maximum: maximum)
            }
            guard request.httpBody == nil else { throw S3Failure.changed }
            if address.path == "/" + bucket {
                guard request.httpMethod == "GET" else { throw S3Failure.changed }
                let xml: String
                if query["list-type"] == "2", query["prefix"] == "Reviewed/", query["delimiter"] == "/" {
                    let added = await copy.row
                    xml = """
                    <ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Name>\(bucket)</Name>
                    <Prefix>Reviewed%2F</Prefix><Delimiter>%2F</Delimiter><EncodingType>url</EncodingType>
                    <IsTruncated>false</IsTruncated>\(added)</ListBucketResult>
                    """
                } else {
                    guard query["versions"] == "", query["encoding-type"] == "url", query["max-keys"] == "100"
                    else { throw S3Failure.changed }
                    let collection = query["prefix"] == "Reviewed/" && query["delimiter"] == "/"
                    guard collection || query["prefix"] == "Reviewed/Deleted.txt" && query["delimiter"] == nil
                    else { throw S3Failure.changed }
                    let prefix = collection ? "Reviewed%2F" : encoded
                    let delimiter = collection ? "<Delimiter>%2F</Delimiter>" : ""
                    let continuing = query["key-marker"] != nil
                    guard !continuing || query["key-marker"] == "Reviewed/Deleted.txt" && query["version-id-marker"] == "selected-marker"
                    else { throw S3Failure.changed }
                    let markers = continuing
                        ? "<KeyMarker>\(encoded)</KeyMarker><VersionIdMarker>selected-marker</VersionIdMarker>"
                        : "<NextKeyMarker>\(encoded)</NextKeyMarker><NextVersionIdMarker>selected-marker</NextVersionIdMarker>"
                    let unavailable = collection ? """
                    <DeleteMarker><Key>Reviewed%2FMarker%20Only.txt</Key><VersionId>other-marker</VersionId>
                    <IsLatest>true</IsLatest><LastModified>2026-11-25T09:00:00Z</LastModified></DeleteMarker>
                    """ : ""
                    let rows = continuing ? """
                    <Version><Key>\(encoded)</Key><VersionId>earlier</VersionId><IsLatest>false</IsLatest>
                    <LastModified>2026-11-24T10:00:00Z</LastModified><ETag>\(tag)</ETag><Size>\(data.count)</Size>
                    <StorageClass>STANDARD</StorageClass></Version>\(unavailable)
                    """ : """
                    <DeleteMarker><Key>\(encoded)</Key><VersionId>selected-marker</VersionId><IsLatest>true</IsLatest>
                    <LastModified>2026-11-25T10:00:00Z</LastModified></DeleteMarker>
                    """
                    xml = """
                    <ListVersionsResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Name>\(bucket)</Name>
                    <Prefix>\(prefix)</Prefix>\(delimiter)<EncodingType>url</EncodingType><IsTruncated>\(!continuing)</IsTruncated>
                    \(markers)\(rows)</ListVersionsResult>
                    """
                }
                return (200, Data(xml.utf8), [:])
            }
            guard address.path == "/\(bucket)/Reviewed/Deleted.txt", query == ["versionId": "earlier"],
                  request.value(forHTTPHeaderField: "If-Match") == tag else { throw S3Failure.changed }
            let headers = ["ETag": tag, "Content-Length": String(data.count), "x-amz-version-id": "earlier"]
            if request.httpMethod == "HEAD", maximum == 0 { return (200, Data(), headers) }
            guard request.httpMethod == "GET", maximum == data.count else { throw S3Failure.changed }
            await reads.record()
            return (200, data, headers)
        })
        let target = try S3BucketTarget(endpoint: "", bucket: bucket, prefix: "Reviewed", region: "us-east-1",
            expectedBucketOwner: large ? nil : "000000000001", service: .amazon)
        let access = try S3AccessKey(id: "generated-access", secret: "generated-secret", sessionToken: "")
        let page = try await session.connect(to: target, using: access)
        try require(page.items.isEmpty && ApplicationS3Bucket.shared.installGenerated(session, page: page, in: browser),
            "Could not open the empty, versioned S3 prefix")
        let tab = browser.activeID
        guard let owner = browser.currentS3BucketTab else { throw Failure.invalid }
        if large {
            var correctlyHeld = false
            owner.deletedObjectChoiceForVerification = { report, view in
                let action = find("Download a Copy…", in: view)
                correctlyHeld = report.items.contains { $0.requiresDownloadStaging && !$0.canSaveNewCopy } && action?.isEnabled == false
                return nil
            }
            browser.showDeletedS3Objects(nil)
            try await wait("A larger deleted S3 version waits for private staging") { !owner.isLoading && correctlyHeld }
            try require(await reads.count == 0, "The unavailable staging case requested an object body")
            let state = root.appendingPathComponent("deleted-s3-private-staging", isDirectory: true)
            try await PrivateStateDirectory(directory: state).prepare()
            owner.downloadStagingForVerification = state
        }
        owner.deletedObjectChoiceForVerification = { report, view in
            @MainActor func offersDownload(_ view: NSView) -> Bool {
                if let button = view as? NSButton, button.title == "Download a Copy…" { return button.isEnabled }
                return view.subviews.contains { offersDownload($0) }
            }
            guard !report.isIncomplete, report.items.count == 2 && report.items.last?.canDownloadCopy == false && offersDownload(view) else { return nil }
            return report.items.first { $0.name == "Deleted.txt" && $0.canDownloadCopy }.map { .init(id: $0.id) }
        }
        try await verifyCloudVersionDownload(in: browser, root: root, action: #selector(BrowserViewController.showDeletedS3Objects(_:)),
            menuKind: .go, bytes: data, reads: reads, page: { owner.page?.id }, settled: { !owner.isLoading },
            status: { owner.notice }) { owner.versionDownloadDestinationForVerification = $0 }
        if large {
            owner.deletedObjectChoiceForVerification = nil
            browser.closeTab(id: tab)
            await ApplicationS3Bucket.shared.closeAndDrain()
            return
        }

        let state = root.appendingPathComponent("deleted-s3-copy-activity", isDirectory: true)
        try await PrivateStateDirectory(directory: state).prepare()
        owner.uploadHistoryForVerification = .init(stateDirectory: state)
        let previousPrompt = browser.operationNamePrompt
        defer { browser.operationNamePrompt = previousPrompt }
        var choseCopy = false
        owner.deletedObjectChoiceForVerification = { report, view in
            let button = UIVerification.viewTree(from: view).compactMap { $0 as? NSButton }
                .first { $0.accessibilityIdentifier() == "s3-deleted-copy" }
            guard button?.isEnabled == true, let row = report.items.first(where: { $0.canSaveNewCopy }) else { return nil }
            choseCopy = true
            return .init(id: row.id, copyToS3: true)
        }
        browser.operationNamePrompt = { _, _ in nil }
        browser.showDeletedS3Objects(nil)
        try await wait("Cancel the new S3 copy") { choseCopy && !owner.isLoading }
        let readsBeforeCopy = await reads.count
        try require(await copy.writes == 0 && readsBeforeCopy == 1, "Cancel submitted a remote copy or read another body")
        browser.operationNamePrompt = { _, _ in copy.name }
        browser.showDeletedS3Objects(nil)
        try await wait("Earlier S3 bytes under a different name") {
            !owner.isLoading && owner.page?.items.map(\.name) == [copy.name]
        }
        let versionReads = await reads.count, destinationReads = await copy.outcomeReads
        try require(await copy.writes == 1 && versionReads == 2 && destinationReads == 1
            && owner.notice == "Created “\(copy.name)” from the earlier version.", "The exact earlier S3 copy did not settle")
        owner.deletedObjectChoiceForVerification = nil
        browser.closeTab(id: tab)
        await ApplicationS3Bucket.shared.closeAndDrain()
    }

    private static func verifyS3VersionCopy(in browser: BrowserViewController, root: URL, owner: S3BucketTabController,
        copy: GeneratedS3EarlierCopy, historicalReads: GeneratedProviderBodyReads, currentReads: GeneratedProviderBodyReads) async throws {
        let state = root.appendingPathComponent("earlier-s3-copy-activity", isDirectory: true)
        try await PrivateStateDirectory(directory: state).prepare()
        owner.uploadHistoryForVerification = .init(stateDirectory: state)
        let action = #selector(BrowserViewController.copyEarlierS3Version(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let item = BrowserMenus.commandItem(action, in: menu) else { throw Failure.missingButton }
        try require(!browser.validateMenuItem(item), "The version copy did not require a selected current object")
        owner.listing.selectSourceIndex(0)
        let name = copy.name
        var selectedVersion = false
        owner.versionCopyChoiceForVerification = { report, _ in
            guard !report.isIncomplete, let entry = report.entries.first, entry.canCopyToNewObject else { return nil }
            selectedVersion = true
            return entry.id
        }
        let prompt = browser.operationNamePrompt
        defer { browser.operationNamePrompt = prompt; owner.versionCopyChoiceForVerification = nil }
        browser.operationNamePrompt = { _, _ in nil }
        try require(browser.validateMenuItem(item)
            && owner.table.contextMenuProvider?()?.item(withTitle: "Copy Earlier S3 Version…") != nil
            && NSApp.sendAction(action, to: browser, from: item), "Could not dispatch the version copy review")
        try await wait("Cancel the earlier S3 copy") { selectedVersion && !owner.isLoading }
        let cancelled = await historicalReads.count, initialWrites = await copy.writes
        try require(cancelled == 0 && initialWrites == 0, "Cancel downloaded a version or submitted a write")
        browser.operationNamePrompt = { _, _ in name }
        await copy.invalidateFinalVersionHead(true)
        browser.copyEarlierS3Version(nil)
        try await wait("Refuse a changed historical version ID") { !owner.isLoading }
        let changedReads = await historicalReads.count, refusedWrites = await copy.writes
        try require(changedReads == 1 && refusedWrites == 0, "A changed version ID was accepted for publication")
        await copy.invalidateFinalVersionHead(false)
        browser.copyEarlierS3Version(nil)
        try await wait("Verify the earlier data under the new S3 name") {
            !owner.isLoading && owner.page?.items.map(\.name).sorted() == ["History.txt", name]
        }
        let verifiedReads = await historicalReads.count, unchanged = await currentReads.count
        let writes = await copy.writes, readbacks = await copy.outcomeReads
        try require(verifiedReads == 2 && unchanged == 0 && writes == 1 && readbacks == 1
            && owner.notice == "Created “\(name)” from the earlier version.", "The earlier copy did not settle one exact new object")
    }

    private static func verifyS3CurrentDownload(in browser: BrowserViewController, root: URL, owner: S3BucketTabController,
        state: URL, bytes: Data, reads: GeneratedProviderBodyReads) async throws {
        let original = browser.recoverableFileOperations
        let history = root.appendingPathComponent("s3-current-download-history", isDirectory: true)
        browser.recoverableFileOperations = RecoverableFileOperations(journalDirectory: history,
            activity: ApplicationFileActivity.beginOperation, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        defer {
            browser.recoverableFileOperations = original
            owner.downloadDestinationForVerification = nil
        }
        browser.focusBrowserContent()
        let action = #selector(BrowserViewController.downloadS3Selection(_:))
        guard let command = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)) else { throw Failure.missingButton }
        try require(!browser.validateMenuItem(command), "Large S3 download was available without its private store")
        owner.downloadStagingForVerification = state
        var chooserVisits = 0
        owner.downloadDestinationForVerification = { chooserVisits += 1; return nil }
        try require(browser.validateMenuItem(command) && NSApp.sendAction(action, to: browser, from: command),
            "The current S3 object did not offer a staged download")
        try await wait("Cancel the current S3 download") { !owner.isLoading && chooserVisits == 1 }
        try require(await reads.count == 0, "Cancel read the current object")
        let output = root.appendingPathComponent("Current S3 Object.bin")
        owner.downloadDestinationForVerification = { chooserVisits += 1; return output }
        try require(NSApp.sendAction(action, to: browser, from: command), "The current S3 download did not restart")
        try await wait("Publish the checked current S3 object") { !owner.isLoading && chooserVisits == 2 }
        let copy = await Task.detached { OperationAccessFixtureIO.readRegular(output, maximum: bytes.count) }.value
        let names = try FileManager.default.contentsOfDirectory(atPath: state.appendingPathComponent("s3-download-staging").path).sorted()
        try require(await reads.count == 1 && copy == bytes && names == [".record-lock", ".traverse-s3-download-v1"]
            && owner.notice == "Downloaded from S3.", "The current S3 download changed bytes, replayed a request or left a named stage")
    }

    static func verifyS3ArchiveAvailability(in browser: BrowserViewController, root: URL) async throws {
        let history = root.appendingPathComponent("s3-archive-history", isDirectory: true)
        let engine = RecoverableFileOperations(journalDirectory: history, activity: ApplicationFileActivity.beginOperation,
            receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        browser.recoverableFileOperations = engine
        let wire = GeneratedS3ArchiveAvailability()
        let session = S3BucketSession(allowingServerChanges: false, generatedRequest: { try await wire.send($0, limit: $1) })
        let target = try S3BucketTarget(endpoint: "", bucket: "generated-archive-bucket", prefix: "Archive", region: "us-east-1", service: .amazon)
        let key = try S3AccessKey(id: "generated-key", secret: "generated-secret", sessionToken: "")
        let page = try await session.connect(to: target, using: key)
        try require(ApplicationS3Bucket.shared.installGenerated(session, page: page, in: browser), "Open the generated Amazon S3 archive")
        guard let tab = browser.currentS3BucketTab else { throw Failure.invalid }
        tab.listing.selectSourceIndex(0)
        browser.focusBrowserContent()
        let check = #selector(BrowserViewController.checkS3ArchiveAvailability(_:))
        let download = #selector(BrowserViewController.downloadS3RestoredArchive(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let open = BrowserMenus.commandItem(check, in: menu), browser.validateMenuItem(open),
              tab.table.contextMenuProvider?()?.item(withTitle: open.title) != nil,
              BrowserMenus.commandItem(download, in: menu) == nil else { throw Failure.missingButton }
        try require(browser.statusContextButton.title == "Check Availability" && !tab.canOpenSelection && !tab.canDownload,
            "The archived row granted an ordinary download or lost availability")
        try require(NSApp.sendAction(check, to: browser, from: open), "Check the selected archive")
        try await wait("Show archived state in the footer") { !tab.isLoading && browser.status.stringValue.contains("Archived") }
        try require(!tab.canDownloadRestoredArchive, "An unrestored archive offered to download")
        await wire.offerRestoredCopy()
        browser.checkS3ArchiveAvailability(nil)
        try await wait("Show restore expiry and the download action") {
            !tab.isLoading && browser.status.stringValue.contains("Restored until") && tab.canDownloadRestoredArchive
        }
        let ready = BrowserMenus.menu(.file, target: browser)
        guard let copy = BrowserMenus.commandItem(download, in: ready), browser.validateMenuItem(copy),
              tab.table.contextMenuProvider?()?.item(withTitle: copy.title) != nil else { throw Failure.missingButton }
        var choices = 0
        let output = root.appendingPathComponent("source/Restored.txt")
        tab.downloadDestinationForVerification = { choices += 1; return nil }
        try require(NSApp.sendAction(download, to: browser, from: copy), "Route the ready object to the local chooser")
        try await wait("Cancel the archive download") { !tab.isLoading && choices == 1 }
        let before = await wire.counts
        try require(before == [2, 0], "Metadata inspection or Cancel fetched data")
        tab.downloadDestinationForVerification = { choices += 1; return output }
        browser.downloadS3RestoredArchive(nil)
        try await wait("Publish the verified restored object") {
            !tab.isLoading && choices == 2 && FileManager.default.fileExists(atPath: output.path)
        }
        let bytes = wire.bytes
        let count = await wire.counts
        let metadata = try output.resourceValues(forKeys: [.quarantinePropertiesKey])
        let published = try Data(contentsOf: output)
        try require(count == [4, 1] && tab.notice == "Downloaded from S3."
            && published == bytes && metadata.quarantineProperties != nil,
            "The restored object did not match its checked marked local copy")
        await browser.recoveryInspectionTask?.value
        let cold = RecoverableFileOperations(journalDirectory: history, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let records = try await cold.inspectExistingHistory().records
        guard records.count == 1, let record = records.first, record.canUndo else { throw Failure.invalid }
        let undone = await cold.undo(recordID: record.id)
        try require(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output.path),
            "Cold Undo did not remove the restored local copy")
        tab.refresh()
        try await wait("Refresh drops old archive eligibility") { !tab.isLoading && tab.page?.id != page.id && !tab.canDownloadRestoredArchive }
        await ApplicationS3Bucket.shared.closeAndDrain()
    }

    private actor GeneratedS3ArchiveAvailability {
        let bytes = Data("Generated restored S3 file.\n".utf8)
        private let allowsRequest: Bool
        private var restored = false
        private(set) var counts = [0, 0] // HEAD and object GET
        private(set) var posts = 0

        init(allowsRequest: Bool = false) { self.allowsRequest = allowsRequest }

        func offerRestoredCopy() { restored = true }

        func send(_ request: URLRequest, limit: Int) throws -> (Int, Data, [String: String]) {
            let tag = "\"archive-version\"", root = "/generated-archive-bucket"
            guard let url = request.url, let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  parts.host == "s3.us-east-1.amazonaws.com", !allowsRequest
                    || request.value(forHTTPHeaderField: "x-amz-expected-bucket-owner") == "123456789012"
            else { throw Failure.invalid }
            if parts.percentEncodedPath == root {
                guard request.httpMethod == "GET", request.httpBody == nil,
                      parts.queryItems?.contains(.init(name: "prefix", value: "Archive/")) == true
                else { throw Failure.invalid }
                let listing = """
                    <ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Name>generated-archive-bucket</Name>
                    <Prefix>Archive%2F</Prefix><Delimiter>%2F</Delimiter><EncodingType>url</EncodingType><IsTruncated>false</IsTruncated>
                    <Contents><Key>Archive%2FCold.txt</Key><ETag>\(tag)</ETag><Size>\(bytes.count)</Size><StorageClass>DEEP_ARCHIVE</StorageClass></Contents>
                    </ListBucketResult>
                    """
                return (200, Data(listing.utf8), [:])
            }
            guard parts.percentEncodedPath == root + "/Archive/Cold.txt" else { throw Failure.invalid }
            let version = URLQueryItem(name: "versionId", value: "fixed")
            if request.httpMethod == "POST" {
                guard allowsRequest, posts == 0, parts.queryItems == [.init(name: "restore", value: ""), version],
                      request.value(forHTTPHeaderField: "x-amz-request-payer") == nil,
                      request.httpBody.map({ String(decoding: $0, as: UTF8.self) })?.contains("<Days>1</Days>") == true
                else { throw Failure.invalid }
                posts += 1
                return (202, Data(), [:])
            }
            guard request.httpBody == nil, parts.query == nil || allowsRequest && parts.queryItems == [version],
                  request.value(forHTTPHeaderField: "If-Match") == tag else { throw Failure.invalid }
            var headers = ["ETag": tag, "Content-Length": String(bytes.count), "x-amz-version-id": "fixed",
                "x-amz-storage-class": "DEEP_ARCHIVE"]
            if restored { headers["x-amz-restore"] = #"ongoing-request="false", expiry-date="Fri, 01 Jan 2100 00:00:00 GMT""# }
            else if posts == 1 { headers["x-amz-restore"] = #"ongoing-request="true""# }
            if request.httpMethod == "HEAD", limit == 0 {
                counts[0] += 1
                return (200, Data(), headers)
            }
            guard restored, request.httpMethod == "GET", limit == bytes.count else { throw Failure.invalid }
            counts[1] += 1
            return (200, bytes, headers)
        }
    }

    static func verifyS3ArchiveRestore(in browser: BrowserViewController, root: URL) async throws {
        let state = root.appendingPathComponent("s3-archive-activity-state", isDirectory: true)
        try await PrivateStateDirectory(directory: state).prepare()
        let history = S3ArchiveRestoreHistory(stateDirectory: state)
        let wire = GeneratedS3ArchiveAvailability(allowsRequest: true)
        let session = S3BucketSession(allowingArchiveRestores: true, generatedRequest: { try await wire.send($0, limit: $1) })
        let target = try S3BucketTarget(endpoint: "", bucket: "generated-archive-bucket", prefix: "Archive", region: "us-east-1",
            expectedBucketOwner: "123456789012", service: .amazon)
        let key = try S3AccessKey(id: "generated-key", secret: "generated-secret", sessionToken: "")
        let page = try await session.connect(to: target, using: key, permittingArchiveRestoreRequests: true)
        try require(ApplicationS3Bucket.shared.installGenerated(session, page: page, in: browser), "Open the generated Amazon S3 archive")
        guard let tab = browser.currentS3BucketTab, let window = browser.viewIfLoaded?.window else { throw Failure.invalid }
        tab.archiveRestoreHistoryForVerification = history
        tab.listing.selectSourceIndex(0)
        browser.focusBrowserContent()
        let action = #selector(BrowserViewController.requestS3ArchiveRestore(_:))
        let activity = #selector(BrowserViewController.reviewS3ArchiveRestores(_:))
        try require(BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)) == nil,
            "Restore was offered before reading the archived version")
        browser.checkS3ArchiveAvailability(nil)
        try await wait("Offer a reviewed restore in the footer") { tab.canRequestArchiveRestore && browser.statusContextButton.title == "Request Restore…" }
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let request = BrowserMenus.commandItem(action, in: menu), let review = BrowserMenus.commandItem(activity, in: menu),
              browser.validateMenuItem(request), browser.validateMenuItem(review),
              tab.table.contextMenuProvider?()?.item(withTitle: request.title) != nil else { throw Failure.missingButton }
        try require(NSApp.sendAction(action, to: browser, from: request), "Open Amazon S3 restore review")
        try await wait("Show restore confirmation") { find("Cancel", in: window.attachedSheet?.contentView) != nil }
        guard let sheet = window.attachedSheet?.contentView,
              let cancel = find("Cancel", in: sheet), let confirm = find("Request Restore", in: sheet) else { throw Failure.missingButton }
        try require(confirm.keyEquivalent != "\r", "Return could request a billable restore")
        cancel.performClick(nil)
        try await wait("Cancel the restore review") { !tab.isLoading && window.attachedSheet == nil }
        try require(await wire.posts == 0, "Cancelling the restore submitted a request")
        try require(try await session.pendingArchiveRestores(in: page, history: history).isEmpty, "Cancelling the sheet left an intent")

        try require(NSApp.sendAction(action, to: browser, from: request), "Reopen Amazon S3 restore review")
        try await wait("Show restore request button") { find("Request Restore", in: window.attachedSheet?.contentView) != nil }
        guard let submit = find("Request Restore", in: window.attachedSheet?.contentView) else { throw Failure.missingButton }
        submit.performClick(nil)
        try await wait("Settle one accepted restore request") { !tab.isLoading && tab.notice?.contains("accepted the request") == true }
        try require(await wire.posts == 1, "More than one restore request was sent")
        try require(NSApp.sendAction(activity, to: browser, from: review), "Open Archive Activity")
        try await wait("Show the recorded version in Archive Activity") { find("Check Restore Status", in: window.attachedSheet?.contentView) != nil }
        guard let check = find("Check Restore Status", in: window.attachedSheet?.contentView) else { throw Failure.missingButton }
        check.performClick(nil)
        try await wait("Check the recorded version without a second restore") { !tab.isLoading && tab.notice?.contains("recorded version is restoring") == true }
        let counts = await wire.counts
        let posts = await wire.posts
        try require(counts == [4, 0] && posts == 1 && !tab.canDownloadRestoredArchive,
            "Status inspection fetched the body or submitted a restore")
        await ApplicationS3Bucket.shared.closeAndDrain()

        let reader = S3BucketSession(allowingArchiveRestores: true, generatedRequest: { try await wire.send($0, limit: $1) })
        let readOnly = try await reader.connect(to: target, using: key, permittingNewObjects: false)
        try require(ApplicationS3Bucket.shared.installGenerated(reader, page: readOnly, in: browser),
            "Reopen the same AWS archive with read-only authority")
        guard let readOnlyTab = browser.currentS3BucketTab else { throw Failure.invalid }
        readOnlyTab.archiveRestoreHistoryForVerification = history
        readOnlyTab.listing.selectSourceIndex(0)
        browser.focusBrowserContent()
        let readOnlyMenu = BrowserMenus.menu(.file, target: browser)
        guard let readOnlyReview = BrowserMenus.commandItem(activity, in: readOnlyMenu) else { throw Failure.missingButton }
        try require(browser.validateMenuItem(readOnlyReview)
            && BrowserMenus.commandItem(action, in: readOnlyMenu) == nil && !readOnlyTab.canRequestArchiveRestore
            && NSApp.sendAction(activity, to: browser, from: readOnlyReview),
            "Read-only Archive Activity lost the receipt or offered a new restore")
        try await wait("Read-only Archive Activity shows the recorded version") {
            find("Check Restore Status", in: window.attachedSheet?.contentView) != nil
        }
        guard let readOnlyCheck = find("Check Restore Status", in: window.attachedSheet?.contentView) else { throw Failure.missingButton }
        readOnlyCheck.performClick(nil)
        try await wait("Read-only Archive Activity verifies the recorded version") {
            !readOnlyTab.isLoading && readOnlyTab.notice?.contains("recorded version is restoring") == true
        }
        let reopenedCounts = await wire.counts
        try require(await wire.posts == 1 && reopenedCounts[0] > counts[0] && reopenedCounts[1] == 0,
            "The read-only review fetched object contents or resubmitted a restore")
        await ApplicationS3Bucket.shared.closeAndDrain()
    }

    static func verifyS3Browser(in browser: BrowserViewController, root: URL, folderDownloadOnly: Bool = false, paneCopy: Bool = false) async throws {
        if !folderDownloadOnly {
            try require(ApplicationS3Bucket.supportsNewObjects(in: .preview, localPreview: true)
            && !ApplicationS3Bucket.supportsNewObjects(in: .preview, localPreview: false)
            && !ApplicationS3Bucket.supportsNewObjects(in: .publicRelease, localPreview: true)
            && !ApplicationS3Bucket.supportsNewObjects(in: .directPublic, localPreview: true)
            && !ApplicationS3Bucket.supportsNewObjects(in: .appStore, localPreview: true),
                "S3 new-object access escaped the admitted local Preview")
            let command = #selector(BrowserViewController.connectS3Bucket(_:))
            try require(CloudConnectionChooser.newConnectionRoutes(in: browser).contains(.s3Bucket) && browser.commandEnabled(command),
                "S3 storage was missing its native connection command")
            let panel = try await ApplicationS3Bucket.shared.verifyConnectionSurface(settings: browser.settings,
                capture: root.appendingPathComponent("s3-connection.png"))
            try require(panel, "The S3 form lacked its endpoint, masked keys, or keyboard controls")
            let readOnlyPanel = try await ApplicationS3Bucket.shared.verifyConnectionSurface(settings: browser.settings,
                capture: root.appendingPathComponent("s3-read-only.png"), allowingServerChanges: false)
            try require(readOnlyPanel, "The read-only S3 form offered AWS upload controls")
        }
        let bucket = "generated-traverse-bucket"
        let server = "0123456789abcdef0123456789abcdef.r2.cloudflarestorage.com"
        let fileName = "Note & Text.txt"
        let contents = Data("Generated S3 object for the native browser.\n".utf8)
        let secondName = "Second.txt", secondContents = Data("Second generated S3 object.\n".utf8)
        let tag = "\"verified-generated-tag\""
        let reads = GeneratedProviderBodyReads()
        let comparisonVersion = GeneratedS3ComparisonVersion()
        let transport: @Sendable (URLRequest, Int) async throws -> (Int, Data, [String: String]) = { request, limit in
            guard let url = request.url, let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  parts.host == server, parts.port == nil, request.httpBody == nil,
                  let authorization = request.value(forHTTPHeaderField: "Authorization"),
                  authorization.hasPrefix("AWS4-HMAC-SHA256 "), authorization.contains("/auto/s3/aws4_request")
            else { throw S3Failure.differentEndpoint }
            if parts.percentEncodedPath == "/" + bucket {
                guard request.httpMethod == "GET", let query = parts.queryItems,
                      query.first(where: { $0.name == "list-type" })?.value == "2",
                      query.first(where: { $0.name == "encoding-type" })?.value == "url",
                      let prefix = query.first(where: { $0.name == "prefix" })?.value else { throw S3Failure.changed }
                let delimiter = query.first(where: { $0.name == "delimiter" })?.value
                guard delimiter == "/" || folderDownloadOnly && prefix == "FixtureRoot/Reports/" && delimiter == nil
                else { throw S3Failure.changed }
                let body: String
                switch prefix {
                case "FixtureRoot/": body = "<CommonPrefixes><Prefix>FixtureRoot%2FReports%2F</Prefix></CommonPrefixes>"
                case "FixtureRoot/Reports/":
                    body = "<Contents><Key>FixtureRoot%2FReports%2FNote%20%26%20Text.txt</Key><ETag>\(tag)</ETag><Size>\(contents.count)</Size></Contents>"
                        + "<Contents><Key>FixtureRoot%2FReports%2FSecond.txt</Key><ETag>\(tag)</ETag><Size>\(secondContents.count)</Size></Contents>"
                default: throw S3Failure.changed
                }
                let listing = """
                    <ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Name>\(bucket)</Name>
                    <Prefix>\(prefix)</Prefix>\(delimiter == nil ? "" : "<Delimiter>%2F</Delimiter>")<EncodingType>url</EncodingType>
                    <IsTruncated>false</IsTruncated>\(body)</ListBucketResult>
                    """
                return (200, Data(listing.utf8), [:])
            }
            let path = "/" + bucket + "/FixtureRoot/Reports/"
            let data: Data
            switch parts.percentEncodedPath {
            case path + "Note%20%26%20Text.txt": data = contents
            case path + "Second.txt": data = secondContents
            default: throw S3Failure.changed
            }
            guard parts.query == nil, request.value(forHTTPHeaderField: "If-Match") == tag else { throw S3Failure.changed }
            let version = await comparisonVersion.version(for: request.httpMethod)
            let headers = ["ETag": tag, "Content-Length": String(data.count), "x-amz-version-id": version]
            if request.httpMethod == "HEAD", limit == 0 { return (200, Data(), headers) }
            guard request.httpMethod == "GET", limit == data.count else { throw S3Failure.changed }
            await reads.record()
            return (200, data, headers)
        }
        let session = S3BucketSession(allowingServerChanges: false, generatedRequest: transport)
        let target = try S3BucketTarget(endpoint: "https://" + server, bucket: bucket, prefix: "FixtureRoot", region: "", service: .cloudflare)
        let access = try S3AccessKey(id: "generated-access", secret: "generated-secret", sessionToken: "")
        let initial = try await session.connect(to: target, using: access)
        let local = browser.activeID
        try require(ApplicationS3Bucket.shared.installGenerated(session, page: initial, in: browser), "The generated S3 bucket did not open")
        let tab = browser.activeID
        guard let owner = browser.currentS3BucketTab else { throw Failure.invalid }
        try require(browser.isRemoteLocation && browser.activeFileView === owner.table && owner.page?.items.map(\.name) == ["Reports"]
            && browser.statusContext.stringValue.contains("Read-only")
            && browser.statusContext.stringValue.contains("Cloudflare R2")
            && browser.statusContext.stringValue.contains("FixtureRoot/")
            && !browser.commandEnabled(#selector(BrowserViewController.uploadS3File(_:)))
            && browser.cloudStorageLocationRows.contains(where: { $0.location == .s3Bucket(initial.folder) }),
            "S3 storage did not expose its native tab, Locations entry, or read-only state")
        if folderDownloadOnly {
            let objects = [(fileName, contents), (secondName, secondContents)]
            try await verifyS3FolderDownload(owner, in: browser, root: root, objects: objects, reads: reads, paneCopy: paneCopy)
            browser.closeTab(id: tab)
            await ApplicationS3Bucket.shared.closeAndDrain()
            return
        }
        let chooser = try await browser.verifyCloudConnectionChooser(to: root.appendingPathComponent("cloud-connections.png"))
        try require(chooser && browser.verifyOpenCloudChoice(.s3Bucket(initial.folder)), "The native chooser did not focus the open S3 tab")
        owner.listing.selectSourceIndex(0)
        browser.openSelection(nil)
        try await wait("S3 prefix") { owner.page?.folder.name == "Reports" && !owner.isLoading }
        let copyAddress = #selector(BrowserViewController.copyS3FolderAddress(_:))
        let addressMenu = BrowserMenus.menu(.go, target: browser)
        guard let addressCommand = BrowserMenus.commandItem(copyAddress, in: addressMenu) else { throw Failure.missingButton }
        try require(browser.validateMenuItem(addressCommand)
            && owner.table.contextMenuProvider?()?.item(withTitle: addressCommand.title) != nil
            && NSApp.sendAction(copyAddress, to: browser, from: addressCommand),
            "The current S3 folder did not offer its address")
        let address = "s3://\(bucket)/FixtureRoot/Reports/"
        try require(browser.transferPasteboard.string(forType: .string) == address
            && owner.notice == "Copied the S3 folder address.", "The copied address changed the scope or used the server address")
        let copyObject = #selector(BrowserViewController.copyS3ObjectAddress(_:))
        guard let objectCommand = BrowserMenus.commandItem(copyObject, in: addressMenu) else { throw Failure.missingButton }
        owner.table.deselectAll(nil)
        try require(!browser.validateMenuItem(objectCommand), "An unselected S3 object offered a clipboard address")
        owner.listing.selectSourceIndex(0)
        let objectReads = await reads.count
        try require(browser.validateMenuItem(objectCommand)
            && owner.table.contextMenuProvider?()?.item(withTitle: objectCommand.title) != nil
            && NSApp.sendAction(copyObject, to: browser, from: objectCommand), "The selected S3 object did not offer its address")
        try require(await reads.count == objectReads && owner.notice == "Copied the S3 object address."
            && browser.transferPasteboard.string(forType: .string) == address + "Note%20%26%20Text.txt",
            "The selected S3 address was not byte-encoded or triggered a file read")
        try require(owner.canOpenSelection && owner.canDownload
            && !browser.commandEnabled(#selector(BrowserViewController.createFolder(_:)))
            && !browser.commandEnabled(#selector(BrowserViewController.renameSelection(_:)))
            && !browser.commandEnabled(#selector(BrowserViewController.pasteFileURLs(_:))), "S3 exposed mutation commands or lost checked reads")
        browser.openSelection(nil)
        try await wait("S3 selected snapshot") { owner.verifiedSnapshotContents?.encoded == contents && !owner.isLoading }
        try await verifyProviderLocalDraft(in: browser, root: root, contents: contents) { !owner.isLoading }
        owner.table.selectRowIndexes(IndexSet(integersIn: 0..<2), byExtendingSelection: false)
        try require(owner.hasDownloadGroup && owner.table.contextMenuProvider?()?.item(withTitle: "Download Selected Files…") != nil
            && !owner.canOpenSelection && !owner.canShowProperties && !browser.validateMenuItem(objectCommand),
            "S3 did not distinguish a download group from a single object")
        try await verifyProviderCopyToLocalPane(in: browser, root: root, name: fileName, contents: contents,
            additional: [(secondName, secondContents)], readCount: { await reads.count }) { !owner.isLoading }
        owner.listing.selectSourceIndex(0)
        try await verifySingleCloudFileDrop(in: browser, listing: owner.listing, source: owner.localFileDrag, root: root,
            provider: "S3", sourceIndex: 0, name: fileName, bytes: contents, readCount: { await reads.count }, settled: { !owner.isLoading }) {
                owner.notice
            }
        try await verifyS3LocalTextComparison(in: browser, root: root, contents: contents, version: comparisonVersion)
        browser.goUp(nil)
        try await wait("S3 root") { owner.page?.folder == initial.folder && !owner.isLoading }
        let restored = try WorkspaceSession.capture(browser.tabs, activeID: tab)
        try require(restored.tabs.count == browser.tabs.count - 1, "A session-only S3 visit escaped into workspace restoration")
        owner.listing.selectSourceIndex(0)
        browser.openSelection(nil)
        try await wait("Reenter the S3 child before disconnect") { owner.page?.folder.name == "Reports" && !owner.isLoading }
        ApplicationS3Bucket.shared.disconnect(owner)
        guard let disconnected = S3ReconnectVisit(from: browser) else { throw Failure.invalid }
        try require(owner.page == nil && owner.table.numberOfRows == 0 && browser.statusContextButton.title == "Reconnect…",
            "Disconnected S3 retained rows or omitted Reconnect")
        try require(!browser.validateMenuItem(addressCommand), "A disconnected tab offered a stale S3 address")
        try require(browser.hasDefaultReconnectCloudChoiceForVerification(.s3Bucket(disconnected.location)),
            "Cloud Storage did not select the current disconnected S3 tab")
        let controls = try await ApplicationS3Bucket.shared.verifyReconnectSurface(disconnected, settings: browser.settings,
            capture: root.appendingPathComponent("s3-reconnect.png"))
        try require(controls, "The S3 reconnect form changed the scope or retained an access key")
        let fresh = S3BucketSession(generatedRequest: transport)
        let connected = try await fresh.connect(to: target, using: access, matching: disconnected.identity)
        let count = browser.tabs.count
        browser.selectTab(local)
        try require(!browser.hasDefaultReconnectCloudChoiceForVerification(.s3Bucket(disconnected.location))
            && !ApplicationS3Bucket.shared.installGenerated(fresh, page: connected, in: browser, replacing: disconnected),
            "A stale S3 reconnect could replace a different tab")
        browser.selectTab(tab)
        guard let current = S3ReconnectVisit(from: browser) else { throw Failure.invalid }
        try require(ApplicationS3Bucket.shared.installGenerated(fresh, page: connected, in: browser, replacing: current)
            && browser.tabs.count == count && browser.activeID == tab && browser.currentS3BucketTab?.page?.id == connected.id
            && !browser.tabs[browser.activeIndex].canGoBack, "S3 reconnect did not reopen the checked prefix in its original tab")
        browser.closeTab(id: tab)
        await ApplicationS3Bucket.shared.closeAndDrain()
        try require(browser.activeID == local && !ApplicationS3Bucket.shared.hasManagedSession && owner.verifiedSnapshotContents == nil,
            "Closing the S3 tab did not drain its credentials, requests, and snapshots")
        try await verifyS3Upload(in: browser, root: root)
    }

    private static func verifyS3FolderDownload(_ tab: S3BucketTabController, in browser: BrowserViewController, root: URL,
        objects: [(String, Data)], reads: GeneratedProviderBodyReads, paneCopy: Bool) async throws {
        let prior = browser.recoverableFileOperations
        let history = root.appendingPathComponent("s3-folder-download-history")
        browser.recoverableFileOperations = RecoverableFileOperations(journalDirectory: history,
            activity: ApplicationFileActivity.beginOperation, receivedFolderPublicQuarantinePolicy: .sourceQualification)
        defer { browser.recoverableFileOperations = prior; tab.downloadDestinationForVerification = nil }
        tab.listing.selectSourceIndex(0)
        browser.focusBrowserContent()
        if paneCopy {
            let page = tab.page?.id
            try await verifyCloudFolderPaneCopy(in: browser, root: root, history: history, table: tab.table, name: "Reports",
                files: objects, selectionIsCurrent: { tab.page?.id == page }, settled: { !tab.isLoading },
                status: { tab.notice }, readCount: { await reads.count }, beginDrop: { peer in
                    try beginVerifiedCloudFolderDrop(from: tab.table, to: peer,
                        marker: { tab.listing.fileDragWriter?(tab.table.selectedRow) },
                        register: { tab.localFileDrag.beginForVerification(board: $0, sequence: $1) })
                })
            return
        }
        let action = #selector(BrowserViewController.downloadS3FolderSelection(_:))
        guard let file = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)),
              let row = tab.table.contextMenuProvider?()?.item(withTitle: "Download Folder…"), let rowAction = row.action
        else { throw Failure.missingButton }
        let page = tab.page?.id
        var chosen = 0
        tab.downloadDestinationForVerification = { chosen += 1; return nil }
        try require(browser.validateMenuItem(file) && NSApp.sendAction(action, to: browser, from: file), "Open S3 folder download review")
        try await wait("Cancel the checked S3 folder download") { chosen == 1 && !tab.isLoading }
        try require(await reads.count == 0, "Cancel read one of the S3 objects")
        let output = root.appendingPathComponent("Reviewed S3 Folder", isDirectory: true)
        tab.downloadDestinationForVerification = { chosen += 1; return output }
        try require(NSApp.sendAction(rowAction, to: row.target, from: row), "Download the checked S3 folder from its row")
        try await wait("Publish the S3 folder") { !tab.isLoading && tab.notice == "Folder downloaded from S3." }
        let files = await Task.detached { objects.map { OperationAccessFixtureIO.readRegular(output.appendingPathComponent($0.0), maximum: $0.1.count) } }.value
        try require(files == objects.map { Optional($0.1) } && chosen == 2 && tab.page?.id == page,
            "The S3 folder bytes or originating page changed")
        let actualReads = await reads.count
        try require(actualReads == objects.count, "The S3 download did not fetch each reviewed body once")
        for url in [output] + objects.map({ output.appendingPathComponent($0.0) }) {
            let marked = try url.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false
            try require(marked, "The local S3 folder lost an expected mark")
        }
        await browser.recoveryInspectionTask?.value
        let cold = RecoverableFileOperations(journalDirectory: history, receivedFolderPublicQuarantinePolicy: .sourceQualification)
        let records = try await cold.inspectExistingHistory().records
        guard records.count == 1, let receipt = records.first, receipt.canUndo else { throw Failure.invalid }
        let undone = await cold.undo(recordID: receipt.id)
        try require(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output.path),
            "Cold Undo retained the generated local S3 folder")
    }

    private actor GeneratedS3ComparisonVersion {
        private var headsBeforeChange: Int?

        func changeAfterRead() { headsBeforeChange = 2 }
        func reset() { headsBeforeChange = nil }

        func version(for method: String?) -> String {
            guard let remaining = headsBeforeChange else { return "original" }
            if method == "HEAD" {
                guard remaining > 0 else { return "replacement" }
                headsBeforeChange = remaining - 1
            }
            return "original"
        }
    }

    private static func verifyS3LocalTextComparison(in browser: BrowserViewController, root: URL, contents: Data,
                                                    version: GeneratedS3ComparisonVersion) async throws {
        guard let workspace = browser.workspace, let owner = browser.currentS3BucketTab else { throw Failure.invalid }
        let local = root.appendingPathComponent("text-comparison", isDirectory: true)
        let file = local.appendingPathComponent("Local.txt")
        let localContents = Data("Generated local version.\n".utf8)
        try await Task.detached {
            try FileManager.default.createDirectory(at: local, withIntermediateDirectories: false)
            try localContents.write(to: file, options: .withoutOverwriting)
        }.value
        workspace.activate(browser, focus: false)
        try require(workspace.splitActive(at: .trailing, showing: .directory(local)), "The S3 comparison did not have a receiving pane")
        let peer = workspace.activeBrowser
        peer.permitsBackgroundVerification = true
        peer.folderAccess = FolderAccessController(stateDirectory: nil)
        defer {
            peer.closeTab(id: peer.activeID)
            workspace.activate(browser, focus: false)
        }
        try await wait("Local comparison listing") { !peer.isLoading && peer.orderingTask == nil && peer.rowsByURL[file] != nil }
        peer.setFileSelection([file])
        workspace.activate(browser, focus: false)
        owner.listing.selectSourceIndex(0)
        browser.focusBrowserContent()
        let action = #selector(BrowserViewController.compareTextFiles(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let item = BrowserMenus.commandItem(action, in: menu) else { throw Failure.missingButton }
        try require(item.title == "Compare Text with Other Pane…" && browser.validateMenuItem(item)
            && NSApp.sendAction(action, to: browser, from: item), "S3 and local text did not reach the File menu")
        try await wait("Compare S3 and local text") { workspace.textComparisonWindow?.planForVerification != nil }
        guard let first = workspace.textComparisonWindow, let plan = first.planForVerification else { throw Failure.invalid }
        try require(plan.before.encoded == contents && plan.current.encoded == localContents
            && first.labels.source == "Cloudflare R2 and this Mac"
            && plan.sourceEditors.before == nil && plan.sourceEditors.current == nil, "The checked comparison used the wrong text")
        await first.closeAndDrain()
        await version.changeAfterRead()
        try require(browser.compareSelectedText(with: peer), "The checked comparison could not be restarted")
        try await wait("Refuse a changed S3 version after reading local text") {
            guard let next = workspace.textComparisonWindow else { return false }
            return next !== first && !next.hasWorkForVerification
        }
        guard let second = workspace.textComparisonWindow else { throw Failure.invalid }
        try require(second.planForVerification == nil, "A version change with the same S3 ETag presented stale text")
        await second.closeAndDrain()
        await version.reset()
    }

    static func verifyS3Upload(in browser: BrowserViewController, root: URL, larger: Bool = false) async throws {
        let contents = larger ? Data(repeating: 0xc7, count: (16 << 20) + 19) : Data("One generated S3 upload.\n".utf8)
        let fixture = GeneratedS3Upload(contents: contents)
        let session = S3BucketSession(generatedRequest: { try await fixture.send($0, limit: $1) })
        let target = try S3BucketTarget(endpoint: "", bucket: "generated-traverse-bucket",
            prefix: "Reviewed", region: "us-east-1", expectedBucketOwner: "000000000001", service: .amazon)
        let key = try S3AccessKey(id: "generated-key", secret: "generated-secret", sessionToken: "")
        let page = try await session.connect(to: target, using: key)
        let local = browser.activeID
        try require(ApplicationS3Bucket.shared.installGenerated(session, page: page, in: browser), "The upload-enabled S3 bucket did not open")
        guard let owner = browser.currentS3BucketTab else { throw Failure.invalid }
        let tab = browser.activeID
        let input = root.appendingPathComponent("source/AWS.txt")
        try await Task.detached { try contents.write(to: input, options: .withoutOverwriting) }.value
        let privateRoot = root.appendingPathComponent("s3-activity")
        try await PrivateStateDirectory(directory: privateRoot).prepare()
        let history = S3UploadHistory(stateDirectory: privateRoot)
        owner.localUploadsForVerification = [input]
        owner.uploadHistoryForVerification = history
        guard let nested = owner.page?.items.firstIndex(where: { $0.name == "Nested +" && $0.isFolder }) else { throw Failure.invalid }
        owner.listing.selectSourceIndex(nested)
        browser.focusBrowserContent()
        owner.activateSelection()
        try await wait("Open the checked S3 upload prefix") { !owner.isLoading && owner.page?.prefix == "Reviewed/Nested +/" }
        let command = #selector(BrowserViewController.uploadS3File(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let item = BrowserMenus.commandItem(command, in: menu) else { throw Failure.invalid }
        try require(browser.validateMenuItem(item) && owner.page?.canUpload == true,
            "The checked S3 prefix did not offer Upload")
        try require(browser.statusContext.stringValue.contains(" · Reviewed/Nested +/")
            && !browser.statusContext.stringValue.contains(" · Read-only"),
            "The checked S3 footer did not show the writable prefix")
        let previousPrompt = browser.operationNamePrompt
        defer { browser.operationNamePrompt = previousPrompt }
        browser.operationNamePrompt = { _, _ in nil }
        try require(NSApp.sendAction(command, to: browser, from: item), "Could not cancel a generated S3 upload")
        try await wait("Cancel S3 upload confirmation") { !owner.isLoading }
        try require(await fixture.submitted.isEmpty, "Cancelling the S3 upload sent a PUT")

        browser.operationNamePrompt = { _, _ in "Verified.txt" }
        try require(NSApp.sendAction(command, to: browser, from: item), "Could not confirm a generated S3 upload")
        try await wait("S3 upload progress") {
            owner.transferProgress == .init(completed: 0, total: larger ? contents.count : 1) && !browser.statusContextProgress.isHidden
                && browser.statusContextButton.title == "Stop"
        }
        await fixture.release.release()
        try await wait("Verified Amazon S3 upload") {
            !owner.isLoading && owner.page?.items.map(\.name) == ["Verified.txt"]
                && owner.notice == "Uploaded “Verified.txt” to S3." && browser.statusContextProgress.isHidden
        }

        browser.operationNamePrompt = { _, _ in "Unconfirmed.txt" }
        try require(NSApp.sendAction(command, to: browser, from: item), "Could not confirm the generated lost response")
        try await wait("S3 Activity for uncertain upload") {
            !owner.isLoading && owner.hasUploadActivity && browser.statusContextButton.title == "Review…"
        }
        guard let current = owner.page else { throw Failure.invalid }
        let records = try await session.pendingUploads(in: current, history: history)
        guard let receipt = records.first, records.count == 1 else { throw Failure.invalid }
        let readback = try await session.checkUpload(receipt, in: current, history: history)
        try require(receipt.displayName == "Nested + › Unconfirmed.txt" && readback == .matchingObject,
            "S3 Activity could not verify the persisted exact-key outcome")
        if larger {
            let reopened = S3BucketSession(generatedRequest: { try await fixture.send($0, limit: $1) })
            let coldRoot = try await reopened.connect(to: target, using: key)
            guard let folder = coldRoot.items.first(where: { $0.name == "Nested +" })?.folder else { throw Failure.invalid }
            let newPrefix = try await reopened.list(folder)
            let records = try await reopened.pendingUploads(in: newPrefix, history: S3UploadHistory(stateDirectory: privateRoot))
            guard records.count == 1, let pending = records.first else { throw Failure.invalid }
            let restored = try await reopened.checkUpload(pending, in: newPrefix, history: history)
            let streamed = await fixture.streamedUploads
            try require(restored == .matchingObject && pending.id == receipt.id && streamed == 2,
                "Cold S3 Activity must read the full checksum without resending the staged body")
            await reopened.disconnect()
        }
        let localContents = await Task.detached { OperationAccessFixtureIO.readRegular(input, maximum: contents.count) }.value
        try require(await fixture.submitted == ["Verified.txt", "Unconfirmed.txt"] && localContents == contents,
            "S3 Activity replayed a write or the upload changed local bytes")
        guard let source = owner.page?.items.firstIndex(where: { $0.name == "Verified.txt" }) else { throw Failure.invalid }
        owner.listing.selectSourceIndex(source)
        browser.focusBrowserContent()
        let duplicate = #selector(BrowserViewController.duplicateSelection(_:))
        let commands = BrowserMenus.menu(.file, target: browser)
        guard let copy = BrowserMenus.commandItem(duplicate, in: commands) else { throw Failure.invalid }
        try require(copy.title == "Duplicate…" && browser.validateMenuItem(copy), "The uploaded S3 object did not offer Duplicate")
        try require(owner.page?.items[source].canDuplicateWithServerChecksum == larger,
            "The uploaded S3 object did not have its expected Duplicate capability")
        browser.operationNamePrompt = { _, _ in nil }
        try require(NSApp.sendAction(duplicate, to: browser, from: copy), "Could not cancel the native S3 Duplicate")
        try await wait("Cancel S3 Duplicate") { !owner.isLoading }
        try require(await fixture.submitted == ["Verified.txt", "Unconfirmed.txt"], "Cancelling Duplicate made a request")
        if !larger {
            browser.operationNamePrompt = { title, suggested in
                title == "Duplicate in Amazon S3" && suggested == "Verified Copy.txt" ? "Duplicate.txt" : nil
            }
            try require(NSApp.sendAction(duplicate, to: browser, from: copy), "The checked native S3 Duplicate did not dispatch")
            try await wait("Verified server-side S3 copy") {
                !owner.isLoading && owner.notice == "Duplicated as “Duplicate.txt”."
                    && owner.page?.items.contains { $0.name == "Duplicate.txt" } == true
            }
            try require(await fixture.submitted == ["Verified.txt", "Unconfirmed.txt", "Duplicate.txt"],
                "The S3 copy issued an extra or different mutation")
        }
        browser.closeTab(id: tab)
        await ApplicationS3Bucket.shared.closeAndDrain()
        try require(browser.activeID == local && !ApplicationS3Bucket.shared.hasManagedSession, "S3 upload did not drain on close")
    }

    static func verifyCloudflareUpload(in browser: BrowserViewController, root: URL, localImportsOnly: Bool = false) async throws {
        if !localImportsOnly {
            try require(try await ApplicationS3Bucket.shared.verifyConnectionSurface(settings: browser.settings,
                capture: root.appendingPathComponent("r2-connection.png"), allowingCloudflareNewFiles: true),
                "The Cloudflare connection did not offer its isolated unchecked choice")
        }
        let contents = Data("Generated R2 single-file upload.\n".utf8)
        let fixture = GeneratedCloudflareUpload(contents: contents)
        let access = try S3AccessKey(id: "generated-r2-key", secret: "generated-r2-secret", sessionToken: "")
        func target(allow: Bool, service: S3ObjectStorageService = .cloudflare) throws -> S3BucketTarget {
            try .init(endpoint: "https://" + GeneratedCloudflareUpload.host, bucket: "generated-r2-bucket",
                prefix: "Reviewed", region: "", service: service, allowingCloudflareNewFiles: allow)
        }
        let optedIn = try target(allow: true)
        let held = S3BucketSession(generatedRequest: { try await fixture.send($0, limit: $1) })
        do {
            _ = try await held.connect(to: optedIn, using: access)
            throw UIVerification.Failure(message: "Core accepted R2 uploads without its policy grant")
        } catch S3Failure.uploadUnavailable {}
        do {
            _ = try target(allow: true, service: .compatible)
            throw UIVerification.Failure(message: "R2 write opt-in widened a compatible endpoint")
        } catch S3Failure.uploadUnavailable {}
        let session = S3BucketSession(allowingCloudflareNewFiles: true, generatedRequest: { try await fixture.send($0, limit: $1) })
        let readonly = try await session.connect(to: target(allow: false), using: access)
        try require(!readonly.canUpload && !readonly.canReviewUploads && !readonly.canCreate(.textFile) && !readonly.canCreate(.folder),
            "Cloudflare defaulted to write access")
        await session.disconnect()
        let page = try await session.connect(to: optedIn, using: access)
        let directory = root.appendingPathComponent("source", isDirectory: true)
        let input = directory.appendingPathComponent("R2 Fixture.txt")
        try contents.write(to: input, options: .withoutOverwriting)
        let local = browser.activeID
        try require(ApplicationS3Bucket.shared.installGenerated(session, page: page, in: browser), "Open generated Cloudflare R2")
        guard let owner = browser.currentS3BucketTab else { throw Failure.invalid }
        let tab = browser.activeID
        let state = root.appendingPathComponent("r2-activity", isDirectory: true)
        try await PrivateStateDirectory(directory: state).prepare()
        let history = S3UploadHistory(stateDirectory: state)
        owner.uploadHistoryForVerification = history
        if localImportsOnly {
            try await verifyCloudflareLocalImports(in: browser, owner: owner, input: input, contents: contents, fixture: fixture)
            browser.closeTab(id: tab)
            await ApplicationS3Bucket.shared.closeAndDrain()
            return
        }
        owner.localUploadsForVerification = [input]
        browser.focusBrowserContent()
        let action = #selector(BrowserViewController.uploadS3File(_:)), menu = BrowserMenus.menu(.file, target: browser)
        guard let command = BrowserMenus.commandItem(action, in: menu), browser.validateMenuItem(command),
              command.title == "Upload to Cloudflare R2…", owner.table.contextMenuProvider?()?.item(withTitle: command.title) != nil
        else { throw Failure.missingButton }
        try require(owner.canCreateFolder && !owner.canUploadLocalFolder
            && !owner.canDuplicateSelection && BrowserMenus.commandItem(#selector(BrowserViewController.uploadS3Folder(_:)), in: menu) == nil,
            "The Cloudflare folder command did not stay separate from Amazon-only uploads")
        let previous = browser.operationNamePrompt
        defer { browser.operationNamePrompt = previous }
        var reviews = 0
        browser.operationNamePrompt = { title, initial in
            if title == "Upload to Cloudflare R2" && initial == input.lastPathComponent { reviews += 1 }
            return nil
        }
        try require(NSApp.sendAction(action, to: browser, from: command), "Review the single Cloudflare upload")
        try await wait("Cancel before the R2 submission") { !owner.isLoading && reviews == 1 }
        try require(await fixture.submissions == [], "Cancel changed Cloudflare storage")

        let oversized = directory.appendingPathComponent("Oversized.bin")
        try await Task.detached {
            try Data().write(to: oversized, options: .withoutOverwriting)
            let file = try FileHandle(forWritingTo: oversized)
            defer { try? file.close() }
            try file.truncate(atOffset: UInt64(S3BucketSession.maximumCloudflareUploadBytes + 1))
        }.value
        owner.localUploadsForVerification = [oversized]
        try require(NSApp.sendAction(action, to: browser, from: command), "Check the R2 size limit")
        try await wait("Refuse an oversized Cloudflare upload") {
            !owner.isLoading && owner.notice == S3Failure.cloudflareUploadSize.userMessage
        }
        try require(await fixture.submissions == [] && reviews == 1, "The oversized input reached review or submission")
        owner.localUploadsForVerification = [input]

        for name in ["Verified.txt", "Occupied.txt", "Interrupted.txt"] {
            browser.operationNamePrompt = { _, _ in name }
            try require(NSApp.sendAction(action, to: browser, from: command), "Dispatch the generated conditional upload")
            try await wait("Receive the checked Cloudflare outcome") { !owner.isLoading }
            switch name {
            case "Verified.txt":
                try require(owner.notice == "Uploaded “Verified.txt” to Cloudflare R2."
                    && owner.page?.items.map(\.name) == [name], "The exact R2 copy did not refresh")
            case "Occupied.txt":
                try require(owner.notice == S3Failure.nameInUse.userMessage, "The concurrent occupant did not refuse the upload")
            default:
                try require(owner.hasUploadActivity && owner.notice?.contains("S3 Activity") == true, "The lost R2 response was not reviewable")
            }
        }
        let newText = #selector(BrowserViewController.createTextFile(_:))
        let newFolder = #selector(BrowserViewController.createFolder(_:))
        guard let textCommand = BrowserMenus.commandItem(newText, in: menu), browser.validateMenuItem(textCommand),
              let folderCommand = BrowserMenus.commandItem(newFolder, in: menu), browser.validateMenuItem(folderCommand),
              owner.table.contextMenuProvider?()?.item(withTitle: FilenamePrompt.newFileTitle + "…") != nil else {
            throw Failure.missingButton
        }
        browser.operationNamePrompt = { title, initial in
            if title == "New File in Cloudflare R2" && initial == "Untitled" { reviews += 1 }
            return nil
        }
        try require(NSApp.sendAction(newText, to: browser, from: textCommand), "Review the blank Cloudflare file")
        try await wait("Cancel the blank Cloudflare file") { !owner.isLoading && reviews == 2 }
        try require(await fixture.submissions == ["Verified.txt", "Occupied.txt", "Interrupted.txt"],
            "Cancelling the blank Cloudflare file changed the bucket")
        for name in ["Blank.txt", "BlankOccupied.txt", "BlankInterrupted.txt"] {
            browser.operationNamePrompt = { _, _ in name }
            try require(NSApp.sendAction(newText, to: browser, from: textCommand), "Dispatch the blank Cloudflare file")
            try await wait("Receive the blank Cloudflare file outcome") { !owner.isLoading }
            switch name {
            case "Blank.txt":
                try require(owner.notice == "Created “Blank.txt” in Cloudflare R2."
                    && owner.page?.items.contains(where: { $0.name == name && $0.byteCount == 0 }) == true,
                    "The empty object was not verified and listed")
            case "BlankOccupied.txt":
                try require(owner.notice == S3Failure.nameInUse.userMessage, "The late occupant did not refuse creation")
            default:
                try require(owner.hasUploadActivity && owner.notice?.contains("S3 Activity") == true,
                    "The unconfirmed empty object was not reviewable")
            }
        }
        try await verifyCloudflareCopies(in: browser, owner: owner, session: session, fixture: fixture, menu: menu)
        let wrong = S3BucketSession(allowingCloudflareNewFiles: true, generatedRequest: { try await fixture.send($0, limit: $1) })
        let otherKey = try S3AccessKey(id: "generated-r2-other-key", secret: "generated-other-secret", sessionToken: "")
        let otherPage = try await wrong.connect(to: optedIn, using: otherKey)
        try require(try await wrong.pendingUploads(in: otherPage, history: history).isEmpty,
            "A different R2 access key received the local receipt")
        await wrong.disconnect()
        let cold = S3BucketSession(allowingCloudflareNewFiles: true, generatedRequest: { try await fixture.send($0, limit: $1) })
        let coldPage = try await cold.connect(to: optedIn, using: access)
        let records = try await cold.pendingUploads(in: coldPage, history: S3UploadHistory(stateDirectory: state))
        try require(records.map(\.name).sorted() == ["BlankInterrupted.txt", "DraftInterrupted.txt", "Interrupted.txt"],
            "Cold review did not retain the unconfirmed names")
        for record in records {
            try require(try await cold.checkUpload(record, in: coldPage, history: history) == .matchingObject,
                "Cold review could not verify the exact R2 object")
        }
        let settled = await (fixture.submissions, fixture.occupantsPreserved)
        try require(settled == (["Verified.txt", "Occupied.txt", "Interrupted.txt", "Blank.txt", "BlankOccupied.txt",
            "BlankInterrupted.txt", "Duplicate.txt", "Draft.txt", "DraftInterrupted.txt"], true)
            && OperationAccessFixtureIO.readRegular(input, maximum: contents.count) == contents,
            "The local record retried a write, lost the occupied object, or changed the source")
        await cold.disconnect()
        let groupNames = ["GroupSaved.txt", "GroupInterrupted.txt", "GroupUnsent.txt"]
        let group = groupNames.map { directory.appendingPathComponent($0) }
        try await Task.detached {
            for file in group { try contents.write(to: file, options: .withoutOverwriting) }
        }.value
        owner.localUploadsForVerification = group
        var checkedGroup = false
        browser.operationNamePrompt = { title, target in
            checkedGroup = title == "Upload Files" && target == "generated-r2-bucket/Reviewed/"
            return nil
        }
        try require(NSApp.sendAction(action, to: browser, from: command), "Review the checked Cloudflare upload group")
        try await wait("Cancel the Cloudflare group") { !owner.isLoading && checkedGroup }
        try require(await fixture.submissions == settled.0, "Cancel submitted group data")
        browser.operationNamePrompt = { title, _ in title == "Upload Files" ? "Upload" : nil }
        try require(NSApp.sendAction(action, to: browser, from: command), "Submit the checked Cloudflare upload group")
        try await wait("Verify one object and stop at the uncertain upload") {
            !owner.isLoading && owner.notice?.contains("Verified 1 of 3 uploads.") == true
                && owner.notice?.contains("GroupInterrupted.txt") == true
        }
        try require(await fixture.submissions == settled.0 + Array(groupNames.prefix(2))
            && owner.page?.items.contains(where: { $0.name == groupNames[0] }) == true
            && owner.page?.items.contains(where: { $0.name == groupNames[2] }) == false,
            "The group retained its verified result and stopped without submitting the final file")
        guard let afterGroup = owner.page else { throw Failure.invalid }
        let groupRecords = try await session.pendingUploads(in: afterGroup, history: history)
        guard let uncertain = groupRecords.first(where: { $0.name == groupNames[1] }) else { throw Failure.invalid }
        try require(try await session.checkUpload(uncertain, in: afterGroup, history: history) == .matchingObject,
            "Verify the uncertain group member through S3 Activity without another write")
        let large = directory.appendingPathComponent("Large.bin")
        try await Task.detached {
            try GeneratedCloudflareUpload.largeContents.write(to: large, options: .withoutOverwriting)
        }.value
        owner.localUploadsForVerification = [input, large]
        let beforeLarge = await fixture.submissions
        browser.operationNamePrompt = { _, name in name }
        try require(NSApp.sendAction(action, to: browser, from: command), "Refuse a large file in a group")
        try await wait("Keep the per-file group limit") {
            !owner.isLoading && owner.notice == S3Failure.invalidUploadGroup.userMessage
        }
        try require(await fixture.submissions == beforeLarge, "The oversized group submitted a file")
        owner.localUploadsForVerification = [large]
        try require(NSApp.sendAction(action, to: browser, from: command), "Upload one large Cloudflare object")
        try await wait("Verify the 8 MiB Cloudflare object") {
            !owner.isLoading && owner.notice == "Uploaded “Large.bin” to Cloudflare R2."
                && owner.page?.items.contains(where: { $0.name == "Large.bin" && $0.byteCount == 8 << 20 }) == true
        }
        try require(await fixture.submissions == beforeLarge + ["Large.bin"],
            "The large upload did not publish exactly once")
        browser.focusBrowserContent()
        try require(browser.validateMenuItem(folderCommand), "R2 did not offer a new folder after the group settled")
        var reviewedFolder = false
        let beforeFolder = await fixture.submissions
        browser.operationNamePrompt = { title, suggested in
            reviewedFolder = title == "New Folder in Cloudflare R2" && suggested == "New Folder"
            return nil
        }
        try require(NSApp.sendAction(newFolder, to: browser, from: folderCommand), "Review the R2 folder placeholder")
        try await wait("Cancel the folder placeholder") { !owner.isLoading && reviewedFolder }
        try require(await fixture.submissions == beforeFolder, "Cancel created an R2 folder placeholder")
        browser.operationNamePrompt = { _, _ in "R2Folder" }
        try require(NSApp.sendAction(newFolder, to: browser, from: folderCommand), "Create the R2 folder placeholder")
        try await wait("Verify and display the new R2 folder") {
            !owner.isLoading && owner.notice == "Created folder placeholder “R2Folder” in Cloudflare R2."
        }
        guard let index = owner.page?.items.firstIndex(where: { $0.name == "R2Folder" && $0.isFolder }) else { throw Failure.invalid }
        owner.listing.selectSourceIndex(index)
        owner.activateSelection()
        try await wait("Open the new empty R2 prefix") { !owner.isLoading && owner.page?.prefix == "Reviewed/R2Folder/" }
        try require(await fixture.submissions == beforeFolder + ["R2Folder/"]
            && owner.page?.items.isEmpty == true && !owner.canUploadLocalFolder,
            "R2 did not create exactly one placeholder or exposed folder-data upload")
        browser.closeTab(id: tab)
        await ApplicationS3Bucket.shared.closeAndDrain()
        try require(browser.activeID == local && !ApplicationS3Bucket.shared.hasManagedSession, "The Cloudflare tab did not drain")
    }

    private static func verifyCloudflareLocalImports(in browser: BrowserViewController, owner: S3BucketTabController,
        input: URL, contents: Data, fixture: GeneratedCloudflareUpload) async throws {
        let originalBoard = browser.transferPasteboard, originalPrompt = browser.operationNamePrompt
        let board = NSPasteboard.withUniqueName()
        browser.transferPasteboard = board
        defer {
            browser.clipboardState.clear()
            browser.transferPasteboard = originalBoard
            browser.operationNamePrompt = originalPrompt
            board.releaseGlobally()
        }
        browser.focusBrowserContent()
        try require(BrowserClipboard.write(nil, urls: [input], to: board), "Prepare a generated local clipboard")
        browser.clipboardState.feedback = .init(intent: .move, urls: [input], changeCount: board.changeCount)
        try require(!owner.canPasteLocalFiles, "R2 accepted a Cut offer")
        browser.clipboardState.clear()
        browser.operationNamePrompt = { _, _ in "Pasted.txt" }
        try require(browser.commandEnabled(#selector(BrowserViewController.pasteFileURLs(_:))), "Enable native R2 Paste")
        owner.table.paste(nil)
        try require(BrowserClipboard.write(nil, urls: [input], to: board), "Advance the private clipboard revision")
        try await wait("Refuse an old clipboard offer") { !owner.isLoading && owner.notice == BrowserLocalCopyOffer.changedMessage }
        try require(await fixture.submissions.isEmpty, "A stale clipboard submitted an object")
        owner.table.paste(nil)
        try await wait("Paste a checked R2 copy") { !owner.isLoading && owner.page?.items.contains { $0.name == "Pasted.txt" } == true }

        let drop = FixtureDraggingInfo(board: board, source: nil, sequence: 8_295, allowed: .copy)
        let move = FixtureDraggingInfo(board: board, source: nil, sequence: 8_296, allowed: .move)
        browser.operationNamePrompt = { _, _ in "Dropped.txt" }
        try require(owner.listing.tableView(owner.table, validateDrop: move, proposedRow: -1, proposedDropOperation: .on).isEmpty
            && owner.listing.tableView(owner.table, validateDrop: drop, proposedRow: -1, proposedDropOperation: .on) == .copy
            && owner.listing.tableView(owner.table, acceptDrop: drop, row: -1, dropOperation: .on)
            && !owner.listing.tableView(owner.table, acceptDrop: drop, row: -1, dropOperation: .on), "Admit the Copy drop exactly once")
        try await wait("Verify the dropped R2 object") { !owner.isLoading && owner.page?.items.contains { $0.name == "Dropped.txt" } == true }

        guard let workspace = browser.workspace, let window = browser.viewIfLoaded?.window else { throw Failure.invalid }
        workspace.activate(browser, focus: false)
        try require(workspace.splitActive(at: .trailing, showing: .directory(input.deletingLastPathComponent())), "Open the local source pane")
        let source = workspace.activeBrowser
        source.permitsBackgroundVerification = true
        try await wait("List the local source in the second pane") { !source.isLoading && source.rowsByURL[input] != nil }
        source.renderFilePresentation(selection: [input])
        source.focusBrowserContent()
        browser.operationNamePrompt = { _, _ in "Pane.txt" }
        try require(CloudLocalPaneUpload.available(from: source, in: window).contains { $0.title.contains("Cloudflare R2") }
            && source.commandEnabled(#selector(BrowserViewController.copyToOtherPane(_:))), "Offer the exact R2 destination")
        let change = board.changeCount
        source.copyToOtherPane(nil)
        try await wait("Verify Copy to Other Pane") { !owner.isLoading && owner.page?.items.contains { $0.name == "Pane.txt" } == true }
        try require(await fixture.submissions == ["Pasted.txt", "Dropped.txt", "Pane.txt"] && board.changeCount == change
            && OperationAccessFixtureIO.readRegular(input, maximum: contents.count) == contents, "Preserve the source and submit exactly three copies")
    }

    private static func verifyCloudflareCopies(in browser: BrowserViewController, owner: S3BucketTabController,
        session: S3BucketSession, fixture: GeneratedCloudflareUpload, menu: NSMenu) async throws {
        guard let page = owner.page, let index = page.items.firstIndex(where: { $0.name == "Verified.txt" }) else { throw Failure.invalid }
        owner.listing.selectSourceIndex(index)
        browser.focusBrowserContent()
        let action = #selector(BrowserViewController.duplicateSelection(_:))
        guard let command = BrowserMenus.commandItem(action, in: menu), browser.validateMenuItem(command),
              owner.table.contextMenuProvider?()?.item(withTitle: "Duplicate…") != nil else { throw Failure.missingButton }
        let before = await fixture.submissions
        var reviewed = false
        browser.operationNamePrompt = { title, suggestion in
            reviewed = title == "Duplicate in Cloudflare R2" && suggestion == "Verified Copy.txt"
            return nil
        }
        try require(NSApp.sendAction(action, to: browser, from: command), "Review Cloudflare Duplicate")
        try await wait("Cancel the Cloudflare duplicate") { !owner.isLoading && reviewed }
        try require(await fixture.submissions == before, "Cancel submitted an R2 copy")
        browser.operationNamePrompt = { _, _ in "Duplicate.txt" }
        try require(NSApp.sendAction(action, to: browser, from: command), "Dispatch Cloudflare Duplicate")
        try await wait("Verify the Cloudflare duplicate") {
            !owner.isLoading && owner.page?.items.contains(where: { $0.name == "Duplicate.txt" }) == true
        }
        guard let copied = owner.page, let source = copied.items.first(where: { $0.name == "Verified.txt" }) else { throw Failure.invalid }
        let draft = try await session.readEditorDraft(source, in: copied)
        let connected = S3DraftOrigin(tab: owner, draft: draft, page: copied, offersPublishing: true).editorDraft
        guard let publication = connected.publication else { throw Failure.invalid }
        let editor = NativeTextEditorWindow(displayName: "Generated R2 draft", installChrome: { _ in })
        defer { editor.window?.close() }
        editor.configureConnectedDraft(publication.provider, folderName: publication.folderName)
        try require(publication.isAvailable() && editor.cloudDraftButton.title == "Publish to Cloudflare R2…"
            && connected.originalSave == nil, "The editor did not offer only a new Cloudflare copy")
        let edited = try TextDocumentValue.original(GeneratedCloudflareUpload.draftContents)
        do {
            _ = try await owner.publishDraft(edited, named: "Duplicate.txt", of: draft) { true }
            throw Failure.invalid
        } catch S3Failure.nameInUse {}
        let empty = try TextDocumentValue.original(Data())
        let created = try await owner.publishDraft(empty, named: "Draft.txt", of: draft) { true }
        let interrupted = try await owner.publishDraft(edited, named: "DraftInterrupted.txt", of: draft) { true }
        try require(created == .created && interrupted == .needsReview && owner.hasUploadActivity
            && owner.page?.items.contains(where: { $0.name == "Draft.txt" }) == true,
            "The empty draft did not verify or the nonempty draft did not keep its lost reply")
        let originalBytes = try await connected.original.read().encoded
        let preserved = await fixture.copiesPreserved
        try require(originalBytes == fixture.contents && preserved, "The R2 copies changed the original or lost their checked data")
        await fixture.rejectOriginalVersion()
        do {
            _ = try await owner.publishDraft(edited, named: "StaleDraft.txt", of: draft) { true }
            throw Failure.invalid
        } catch S3Failure.changed {}
        let retained = await fixture.submissions
        try require(!retained.contains("StaleDraft.txt"), "A stale original reached R2 publication")
    }

    static func verifyCloudflareOriginalSave(in browser: BrowserViewController, root: URL) async throws {
        try await verifyCloudflareOriginalSave(in: browser, root: root, refusesRefresh: false)
        try await verifyCloudflareOriginalSave(in: browser, root: root, refusesRefresh: true)
    }

    static func verifyCloudflareOriginalSave(in browser: BrowserViewController, root: URL, refusesRefresh: Bool) async throws {
        let fixture = GeneratedR2OriginalSave(refusesRefresh: refusesRefresh)
        let session = S3BucketSession(allowingR2OriginalTextSave: true, generatedRequest: { try await fixture.send($0, limit: $1) })
        let target = try S3BucketTarget(endpoint: "https://" + GeneratedCloudflareUpload.host, bucket: "generated-r2-bucket",
            prefix: "Reviewed", region: "auto", service: .cloudflare)
        let key = try S3AccessKey(id: "generated-key", secret: "generated-secret", sessionToken: "")
        let page = try await session.connect(to: target, using: key, permittingNewObjects: false, permittingR2OriginalTextSave: true)
        try require(ApplicationS3Bucket.shared.installGenerated(session, page: page, in: browser), "Open the guarded R2 fixture")
        guard let owner = browser.currentS3BucketTab, let source = page.items.first, let window = browser.viewIfLoaded?.window else {
            throw Failure.invalid
        }
        let tab = browser.activeID
        let local = root.appendingPathComponent(refusesRefresh ? "r2-stale-save-activity" : "r2-original-save-activity", isDirectory: true)
        try await PrivateStateDirectory(directory: local).prepare()
        let history = R2OriginalTextSaveHistory(stateDirectory: local)
        owner.r2OriginalSaveHistoryForVerification = history
        let original = try await session.readEditorDraft(source, in: page)
        let connected = S3DraftOrigin(tab: owner, draft: original, page: page, offersPublishing: false,
                                      offersOriginalSave: page.permitsR2OriginalTextSave).editorDraft
        guard let save = connected.originalSave else { throw Failure.invalid }
        try require(save.isAvailable() && connected.publication == nil && !page.canUpload,
            "Offer the checked R2 save separately from new uploads")
        let edited = try TextDocumentValue.original(GeneratedR2OriginalSave.edited)

        func submit(_ title: String, contents: TextDocumentValue? = nil) async throws -> String? {
            let task = Task { try await save.save(contents ?? edited, window, { true }) }
            do {
                try await wait("Show the checked R2 original save") { window.attachedSheet != nil }
                guard let button = find(title, in: window.attachedSheet?.contentView) else { throw Failure.missingButton }
                button.performClick(nil)
                return try await task.value
            } catch {
                task.cancel()
                _ = await task.result
                throw error
            }
        }

        let cancelled = try await submit("Cancel"), afterCancel = await fixture.writes
        try require(cancelled == nil && afterCancel == 0, "Cancel submitted a provider write")
        let verified = try await submit("Save Changes")
        let final = await (fixture.writes, fixture.contents)
        try require(verified?.contains("R2 verified your changes") == true && final.0 == 1 && final.1 == edited.encoded,
            "Independently verify the first R2 write")
        if refusesRefresh {
            try require(owner.page?.id == page.id && owner.canSaveR2Draft(original) && !save.isAvailable(),
                "Retire the old editor action if the new listing could not be verified")
        } else {
            try require(owner.page?.id != page.id && !owner.canSaveR2Draft(original) && save.isAvailable(),
                "Rebind the same R2 editor action to the newly verified object")
            let next = try TextDocumentValue.original(GeneratedR2OriginalSave.second)
            let message = try await submit("Save Changes", contents: next)
            let (writes, bytes) = await (fixture.writes, fixture.contents)
            try require(message?.contains("R2 verified your changes") == true && writes == 2 && bytes == next.encoded,
                "A second verified R2 Save requires no local backup deletion or reopened editor")
        }
        guard let refreshed = owner.page,
              !refreshed.isIncomplete else { throw Failure.invalid }
        let records = try await session.pendingR2OriginalTextSaves(in: refreshed, history: history)
        var backups = Set<Data>()
        for record in records { backups.insert(try await history.readBackup(record).encoded) }
        let expectedBackups: Set<Data> = refusesRefresh ? [GeneratedR2OriginalSave.original]
            : [GeneratedR2OriginalSave.original, GeneratedR2OriginalSave.edited]
        try require(backups == expectedBackups, "Retain all exact previous text in local R2 Activity")

        let action = #selector(BrowserViewController.reviewR2OriginalSaves(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let command = BrowserMenus.commandItem(action, in: menu) else { throw Failure.missingButton }
        try require(browser.validateMenuItem(command) && NSApp.sendAction(action, to: browser, from: command),
            "Dispatch R2 Activity for the current bucket")
        try await wait("Open the R2 Activity sheet") { window.attachedSheet != nil }
        guard let button = find("Check Current Object", in: window.attachedSheet?.contentView),
              find("Save Previous Text…", in: window.attachedSheet?.contentView) != nil else { throw Failure.missingButton }
        button.performClick(nil)
        try await wait("Independently check the recorded R2 result") {
            !owner.isLoading && owner.notice == "R2 has the verified edited text."
        }
        try require(await fixture.writes == (refusesRefresh ? 1 : 2), "Review never resubmits the save")
        browser.closeTab(id: tab)
        await ApplicationS3Bucket.shared.closeAndDrain()
    }

    private actor GeneratedR2OriginalSave {
        static let original = Data("Previous R2 text\n".utf8)
        static let edited = Data("Verified new R2 text\n".utf8)
        static let second = Data("Second verified R2 edit\n".utf8)
        let refusesRefresh: Bool
        private(set) var contents = GeneratedR2OriginalSave.original
        private(set) var writes = 0
        private var writeID: String?
        private var tag = "\"" + String(repeating: "a", count: 32) + "\""

        init(refusesRefresh: Bool) { self.refusesRefresh = refusesRefresh }

        func send(_ request: URLRequest, limit: Int) throws -> (Int, Data, [String: String]) {
            guard let url = request.url, url.host() == GeneratedCloudflareUpload.host,
                  let route = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw Failure.invalid }
            let bucket = "generated-r2-bucket"
            let key = "Reviewed/Stored.txt"
            if route.path == "/" + bucket {
                guard request.httpMethod == "GET", let query = route.queryItems,
                      let prefix = query.first(where: { $0.name == "prefix" })?.value,
                      ["Reviewed/", key].contains(prefix) else { throw Failure.invalid }
                if refusesRefresh, prefix == "Reviewed/", writes > 0 { return (503, Data(), [:]) }
                let delimiter = query.contains(.init(name: "delimiter", value: "/")) ? "<Delimiter>%2F</Delimiter>" : ""
                let xml = """
                    <ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Name>\(bucket)</Name>
                    <Prefix>\(prefix.replacingOccurrences(of: "/", with: "%2F"))</Prefix>\(delimiter)<EncodingType>url</EncodingType>
                    <IsTruncated>false</IsTruncated><Contents><Key>Reviewed%2FStored.txt</Key><ETag>\(tag)</ETag>
                    <Size>\(contents.count)</Size><StorageClass>STANDARD</StorageClass></Contents></ListBucketResult>
                    """
                return (200, Data(xml.utf8), [:])
            }
            guard route.path == "/" + bucket + "/" + key, route.query == nil,
                  request.value(forHTTPHeaderField: "If-Match").map({ $0 == tag }) != false else { throw Failure.invalid }
            if request.httpMethod == "PUT" {
                let expected = writes == 0 ? Self.edited : Self.second
                guard writes < (refusesRefresh ? 1 : 2), limit == 0, request.httpBody == expected,
                      request.value(forHTTPHeaderField: "If-Match") == tag,
                      request.value(forHTTPHeaderField: "If-None-Match") == nil,
                      let marker = request.value(forHTTPHeaderField: "x-amz-meta-traverse-write-id"),
                      UUID(uuidString: marker) != nil else { throw Failure.invalid }
                writes += 1
                contents = expected
                tag = "\"" + String(repeating: writes == 1 ? "b" : "c", count: 32) + "\""
                writeID = marker
                return (200, Data(), ["ETag": tag])
            }
            var headers = ["Content-Type": "text/plain", "ETag": tag, "Content-Length": String(contents.count),
                "Last-Modified": "Wed, 02 Dec 2026 00:00:00 GMT"]
            headers["x-amz-meta-traverse-write-id"] = writeID
            if request.httpMethod == "HEAD", limit == 0 { return (200, Data(), headers) }
            guard request.httpMethod == "GET", limit == contents.count else { throw Failure.invalid }
            return (200, contents, headers)
        }
    }

    private actor GeneratedCloudflareUpload {
        static let host = "0123456789abcdef0123456789abcdef.r2.cloudflarestorage.com"
        static let draftContents = Data("Edited in a local Traverse draft.\n".utf8)
        static let largeContents = Data(repeating: 0x52, count: 8 << 20)
        let contents: Data
        private let occupant = Data("Generated existing object".utf8)
        private let markerHeader = "x-amz-meta-traverse-publication"
        private let directory = "/generated-r2-bucket"
        private let tag = #""checked-r2-object""#
        private var objects: [String: (bytes: Data, marker: String)] = [:]
        private var rejectsOriginalTag = false
        private(set) var submissions: [String] = []
        var occupantsPreserved: Bool { ["Occupied.txt", "BlankOccupied.txt"].allSatisfy { objects[$0]?.bytes == occupant } }
        var copiesPreserved: Bool {
            ["Verified.txt", "Duplicate.txt"].allSatisfy { objects[$0]?.bytes == contents }
                && objects["Draft.txt"]?.bytes.isEmpty == true && objects["DraftInterrupted.txt"]?.bytes == Self.draftContents
        }

        init(contents: Data) { self.contents = contents }
        func rejectOriginalVersion() { rejectsOriginalTag = true }

        func send(_ request: URLRequest, limit: Int) throws -> (Int, Data, [String: String]) {
            guard let url = request.url, url.host() == Self.host,
                  let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  let signed = request.value(forHTTPHeaderField: "Authorization"),
                  signed.contains("/auto/s3/aws4_request"),
                  request.value(forHTTPHeaderField: "x-amz-expected-bucket-owner") == nil else { throw Failure.invalid }
            if parts.percentEncodedPath == directory {
                guard request.httpMethod == "GET", let query = parts.queryItems,
                      let prefix = query.first(where: { $0.name == "prefix" })?.value,
                      prefix == "Reviewed/" || prefix == "Reviewed/R2Folder/" else { throw Failure.invalid }
                let grouped = query.contains(.init(name: "delimiter", value: "/"))
                let rows = objects.sorted { $0.key < $1.key }.compactMap { name, object -> String? in
                    let key = "Reviewed/" + name
                    guard key.hasPrefix(prefix) else { return nil }
                    let escaped = key.replacingOccurrences(of: "/", with: "%2F")
                    if grouped, key != prefix, name.hasSuffix("/") {
                        return "<CommonPrefixes><Prefix>\(escaped)</Prefix></CommonPrefixes>"
                    }
                    return "<Contents><Key>\(escaped)</Key><ETag>\(tag)</ETag><Size>\(object.bytes.count)</Size></Contents>"
                }.joined()
                let delimiter = grouped ? "<Delimiter>%2F</Delimiter>" : ""
                let escapedPrefix = prefix.replacingOccurrences(of: "/", with: "%2F")
                let xml = """
                    <ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Name>generated-r2-bucket</Name>
                    <Prefix>\(escapedPrefix)</Prefix>\(delimiter)<EncodingType>url</EncodingType>
                    <IsTruncated>false</IsTruncated>\(rows)</ListBucketResult>
                    """
                return (200, Data(xml.utf8), [:])
            }
            let prefix = directory + "/Reviewed/"
            let path = parts.percentEncodedPath
            let name = String(path.dropFirst(prefix.count))
            guard path.hasPrefix(prefix), parts.query == nil,
                  ["Verified.txt", "Occupied.txt", "Interrupted.txt", "Blank.txt", "BlankOccupied.txt", "BlankInterrupted.txt",
                   "Duplicate.txt", "Draft.txt", "DraftInterrupted.txt", "GroupSaved.txt", "GroupInterrupted.txt", "GroupUnsent.txt",
                   "Pasted.txt", "Dropped.txt", "Pane.txt", "Large.bin", "R2Folder/"].contains(name)
            else { throw Failure.invalid }
            let occupied = name == "Occupied.txt" || name == "BlankOccupied.txt"
            if rejectsOriginalTag && name == "Verified.txt" { return (412, Data(), [:]) }
            if request.httpMethod == "PUT" {
                let blank = name.hasPrefix("Blank") || name == "Draft.txt"
                let bytes: Data
                switch name {
                case "Large.bin": bytes = Self.largeContents
                case "DraftInterrupted.txt": bytes = Self.draftContents
                case "R2Folder/": bytes = Data()
                default: bytes = blank ? Data() : contents
                }
                let md5 = Data(Insecure.MD5.hash(data: bytes)).base64EncodedString()
                let type = blank ? "text/plain;charset=utf-8" : "application/octet-stream"
                guard objects[name] == nil, request.httpBody == bytes, limit == 0, signed.contains("if-none-match"),
                      signed.contains("content-md5"), request.value(forHTTPHeaderField: "If-None-Match") == "*",
                      request.value(forHTTPHeaderField: "Content-MD5") == md5, request.value(forHTTPHeaderField: "Content-Type") == type,
                      request.value(forHTTPHeaderField: "x-amz-checksum-sha256") == nil,
                      request.value(forHTTPHeaderField: "x-amz-copy-source") == nil,
                      let marker = request.value(forHTTPHeaderField: markerHeader), UUID(uuidString: marker) != nil
                else { throw Failure.invalid }
                submissions.append(name)
                if occupied {
                    objects[name] = (occupant, "other-writer")
                    return (412, Data(), [:])
                }
                objects[name] = (bytes, marker)
                return (name.hasSuffix("Interrupted.txt") ? 503 : 200, Data(), ["ETag": tag])
            }
            guard let object = objects[name] else { return (404, Data(), [:]) }
            let fields = ["ETag": tag, "Content-Length": String(object.bytes.count), markerHeader: object.marker]
            if request.httpMethod == "HEAD" && limit == 0 { return (200, Data(), fields) }
            guard request.httpMethod == "GET", request.value(forHTTPHeaderField: "If-Match") == tag, limit == object.bytes.count,
                  !occupied else { throw Failure.invalid }
            return (200, object.bytes, fields)
        }
    }

    static func verifyS3NewItems(in browser: BrowserViewController, root: URL) async throws {
        let fixture = GeneratedS3Upload(contents: Data("Existing generated object".utf8))
        let session = S3BucketSession(generatedRequest: { try await fixture.send($0, limit: $1) })
        let target = try S3BucketTarget(endpoint: "", bucket: "generated-traverse-bucket",
            prefix: "Reviewed", region: "us-east-1", expectedBucketOwner: "000000000001", service: .amazon)
        let key = try S3AccessKey(id: "generated-key", secret: "generated-secret", sessionToken: "")
        let page = try await session.connect(to: target, using: key)
        let local = browser.activeID
        try require(ApplicationS3Bucket.shared.installGenerated(session, page: page, in: browser), "Open creation fixture in Amazon S3")
        guard let owner = browser.currentS3BucketTab else { throw Failure.invalid }
        let tab = browser.activeID, privateRoot = root.appendingPathComponent("s3-new-items-activity")
        try await PrivateStateDirectory(directory: privateRoot).prepare()
        owner.uploadHistoryForVerification = S3UploadHistory(stateDirectory: privateRoot)
        guard let nested = owner.page?.items.firstIndex(where: { $0.name == "Nested +" && $0.isFolder }) else { throw Failure.invalid }
        owner.listing.selectSourceIndex(nested)
        browser.focusBrowserContent()
        owner.activateSelection()
        try await wait("Open the Amazon S3 parent") { !owner.isLoading && owner.page?.prefix == "Reviewed/Nested +/" }
        let menu = BrowserMenus.menu(.file, target: browser)
        let folder = #selector(BrowserViewController.createFolder(_:)), text = #selector(BrowserViewController.createTextFile(_:))
        guard let newFolder = BrowserMenus.commandItem(folder, in: menu), let newText = BrowserMenus.commandItem(text, in: menu)
        else { throw Failure.invalid }
        try require(newFolder.title == "New Folder…" && browser.validateMenuItem(newFolder) && browser.validateMenuItem(newText),
            "The active Amazon S3 prefix did not offer ordinary New commands")
        let previousPrompt = browser.operationNamePrompt
        defer { browser.operationNamePrompt = previousPrompt }
        browser.operationNamePrompt = { _, _ in nil }
        try require(NSApp.sendAction(text, to: browser, from: newText), "Dispatch new file cancellation")
        try await wait("Cancel the S3 new-item review") { !owner.isLoading }
        try require(await fixture.submitted.isEmpty, "Cancel sent an S3 write")
        browser.operationNamePrompt = { title, suggested in
            if title == "New File in Amazon S3", suggested == "Untitled" { return "Blank.txt" }
            if title == "New Folder in Amazon S3", suggested == "New Folder" { return "Empty Folder" }
            return nil
        }
        try require(NSApp.sendAction(text, to: browser, from: newText), "Dispatch ordinary New Text File")
        try await wait("New blank object appears and is selected") {
            !owner.isLoading && owner.notice == "Created “Blank.txt” in Amazon S3."
                && owner.page?.items.first?.byteCount == 0 && owner.listing.selectedSourceIndex == 0
        }
        let openTab = #selector(BrowserViewController.openS3FolderInNewTab(_:))
        guard let tabItem = BrowserMenus.commandItem(openTab, in: menu) else { throw Failure.invalid }
        try require(!browser.validateMenuItem(tabItem), "A blank S3 object offered folder-tab navigation")
        try require(NSApp.sendAction(folder, to: browser, from: newFolder), "Dispatch ordinary New Folder")
        try await wait("New marker appears as a selected folder") {
            !owner.isLoading && owner.notice == "Created “Empty Folder” in Amazon S3."
                && owner.page?.items.first?.isFolder == true && owner.listing.selectedSourceIndex == 0
        }
        guard let parentPage = owner.page else { throw Failure.invalid }
        try require(browser.validateMenuItem(tabItem) && owner.table.contextMenuProvider?()?.item(withTitle: "Open Folder in New Tab") != nil,
            "An eligible S3 folder omitted the new tab action")
        try require(NSApp.sendAction(openTab, to: browser, from: tabItem), "Dispatch S3 Open Folder in New Tab")
        try await wait("New S3 folder opens empty in a separate tab") {
            browser.activeID != tab && browser.currentS3BucketTab?.page?.prefix == "Reviewed/Nested +/Empty Folder/"
                && browser.currentS3BucketTab?.page?.items.isEmpty == true
        }
        guard let child = browser.currentS3BucketTab, let opened = child.page else { throw Failure.invalid }
        let childTab = browser.activeID
        try require(owner.page?.id == parentPage.id && parentPage.folder.connectionID != opened.folder.connectionID
            && parentPage.reconnectIdentity == opened.reconnectIdentity, "Opening a new tab changed the original S3 view or account")
        let setting = browser.settings.newTabDestination
        browser.settings.newTabDestination = .currentFolder
        defer { browser.settings.newTabDestination = setting }
        browser.nameCurrentCloudConnection("Generated Objects")
        browser.newTab(nil)
        try await wait("Open the active S3 prefix through New Tab") {
            browser.activeID != childTab && browser.currentS3BucketTab?.page?.prefix == opened.prefix
                && browser.currentS3BucketTab?.page?.folder.connectionID != opened.folder.connectionID
        }
        guard let duplicate = browser.currentS3BucketTab, let repeated = duplicate.page else { throw Failure.invalid }
        let duplicateTab = browser.activeID
        try require(browser.tabs[browser.activeIndex].connectionName(for: .s3Bucket(repeated.folder)) == "Generated Objects"
            && child.page?.id == opened.id && repeated.reconnectIdentity == opened.reconnectIdentity,
            "New Tab lost the S3 connection name, original page, or account")
        browser.closeTab(id: tab)
        browser.closeTab(id: childTab)
        duplicate.refresh()
        try await wait("Independent S3 tab refreshes after both origins close") { !duplicate.isLoading && duplicate.page?.id != repeated.id }
        try require(browser.activeID == duplicateTab && duplicate.page?.prefix == opened.prefix && duplicate.page?.canUpload == opened.canUpload,
            "The independent S3 tab lost its checked prefix or write opt-in")
        try require(await fixture.submitted == ["Blank.txt", "Empty Folder/"], "S3 New commands sent extra or different keys")
        browser.closeTab(id: duplicateTab)
        await ApplicationS3Bucket.shared.closeAndDrain()
        try require(browser.activeID == local && !ApplicationS3Bucket.shared.hasManagedSession, "The S3 creation test did not drain")
    }

    static func verifyS3FolderUpload(in browser: BrowserViewController, root: URL) async throws {
        let bytes = Data("Generated upload folder source.\n".utf8)
        let local = root.appendingPathComponent("S3 Local Folder", isDirectory: true)
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: false)
        try bytes.write(to: local.appendingPathComponent("A.txt"), options: .withoutOverwriting)
        try GeneratedS3Upload.secondChild.write(to: local.appendingPathComponent("B.bin"), options: .withoutOverwriting)
        let fixture = GeneratedS3Upload(contents: bytes)
        let session = S3BucketSession(generatedRequest: { try await fixture.send($0, limit: $1) })
        let target = try S3BucketTarget(endpoint: "", bucket: "generated-traverse-bucket", prefix: "Reviewed", region: "us-east-1",
            expectedBucketOwner: "000000000001", service: .amazon)
        let key = try S3AccessKey(id: "generated-key", secret: "generated-secret", sessionToken: "")
        let start = try await session.connect(to: target, using: key)
        try require(ApplicationS3Bucket.shared.installGenerated(session, page: start, in: browser), "Open the S3 folder upload fixture")
        guard let owner = browser.currentS3BucketTab, let child = start.items.firstIndex(where: { $0.name == "Nested +" && $0.isFolder })
        else { throw Failure.invalid }
        let state = root.appendingPathComponent("s3-folder-upload-activity", isDirectory: true)
        try await PrivateStateDirectory(directory: state).prepare()
        owner.uploadHistoryForVerification = .init(stateDirectory: state)
        owner.localFolderForVerification = local
        browser.focusBrowserContent()
        owner.listing.selectSourceIndex(child)
        owner.activateSelection()
        try await wait("Open the S3 folder upload parent") { !owner.isLoading && owner.page?.prefix == "Reviewed/Nested +/" }
        let menu = BrowserMenus.menu(.file, target: browser), action = #selector(BrowserViewController.uploadS3Folder(_:))
        guard let command = BrowserMenus.commandItem(action, in: menu), browser.validateMenuItem(command),
              owner.table.contextMenuProvider?()?.item(withTitle: command.title) != nil else { throw Failure.missingButton }
        let prior = browser.operationNamePrompt
        defer { browser.operationNamePrompt = prior }
        browser.operationNamePrompt = { _, _ in nil }
        try require(NSApp.sendAction(action, to: browser, from: command), "Cancel S3 Upload Folder")
        try await wait("Finish cancelling S3 Upload Folder") { !owner.isLoading }
        try require(await fixture.submitted.isEmpty, "Cancel wrote an S3 key")
        browser.operationNamePrompt = { title, initial in
            title == "Upload Folder to Amazon S3" && initial == "S3 Local Folder" ? "Upload Folder" : nil
        }
        try await verifyReviewedLocalFolderDrop(local, into: browser, listing: owner.listing) {
            !owner.isLoading && owner.page?.items.first?.name == "Upload Folder" && owner.notice == "Uploaded the folder to Amazon S3."
        }
        try require(await fixture.submitted == ["Upload Folder/", "Upload Folder/A.txt", "Upload Folder/B.bin"],
            "The S3 upload did not create exactly one folder marker and the reviewed children")
        owner.listing.selectSourceIndex(0)
        owner.activateSelection()
        try await wait("List the uploaded S3 children") { !owner.isLoading && owner.page?.items.map(\.name) == ["A.txt", "B.bin"] }
        try require(OperationAccessFixtureIO.readRegular(local.appendingPathComponent("A.txt"), maximum: bytes.count) == bytes,
            "S3 Upload Folder changed the local source")

        owner.table.onUp?()
        try await wait("Return to the S3 upload parent") { !owner.isLoading && owner.page?.prefix == "Reviewed/Nested +/" }
        browser.focusBrowserContent()
        let names = ["A.txt", "B.bin"], files = names.map { local.appendingPathComponent($0) }
        let previous = browser.transferPasteboard, clipboard = NSPasteboard.withUniqueName()
        browser.transferPasteboard = clipboard
        defer { browser.transferPasteboard = previous; clipboard.releaseGlobally() }
        let paste = #selector(BrowserViewController.pasteFileURLs(_:))
        let submitted = await fixture.submitted
        try require(BrowserClipboard.write(nil, urls: files, to: clipboard) && browser.commandEnabled(paste)
            && owner.table.contextMenuProvider?()?.item(withTitle: "Paste a Copy…") != nil, "S3 group Paste did not appear")
        browser.operationNamePrompt = { _, _ in nil }
        try require(NSApp.sendAction(paste, to: browser, from: nil), "Dispatch group Paste review")
        try await wait("Cancel the S3 group review") { !owner.isLoading }
        try require(await fixture.submitted == submitted, "Cancel submitted an S3 key")
        browser.operationNamePrompt = { title, target in
            title == "Upload Files" && target.hasSuffix("Reviewed/Nested +/") ? "Approved" : nil
        }
        try require(NSApp.sendAction(paste, to: browser, from: nil) && BrowserClipboard.write(nil, urls: files, to: clipboard),
            "Replace the generated S3 clipboard offer")
        try await wait("Refuse the replaced S3 clipboard") { !owner.isLoading && owner.notice == BrowserLocalCopyOffer.changedMessage }
        try require(await fixture.submitted == submitted, "The retired clipboard submitted an S3 object")
        try require(NSApp.sendAction(paste, to: browser, from: nil), "Dispatch current S3 group Paste")
        try await wait("Show the verified S3 group paste") {
            !owner.isLoading && owner.notice == "Verified 2 of 2 uploads."
                && names.allSatisfy { name in owner.page?.items.contains(where: { $0.name == name }) == true }
        }
        try require(await fixture.submitted == submitted + names
            && OperationAccessFixtureIO.readRegular(files[1], maximum: GeneratedS3Upload.secondChild.count) == GeneratedS3Upload.secondChild,
            "S3 group Paste changed a local source or submitted extra keys")
    }

    static func verifyReviewedLocalFolderDrop(_ folder: URL, into browser: BrowserViewController,
                                                       listing: CloudFileListingView, settled: @MainActor () -> Bool) async throws {
        guard let workspace = browser.workspace else { throw Failure.invalid }
        workspace.activate(browser, focus: false)
        try require(workspace.splitActive(at: .trailing, showing: .directory(folder.deletingLastPathComponent())),
            "Open the local folder source pane")
        let peer = workspace.activeBrowser
        peer.permitsBackgroundVerification = true
        peer.dragDrop.permitsVerification = true
        let board = NSPasteboard.withUniqueName()
        defer {
            peer.dragDrop.endSourceForVerification()
            _ = workspace.closeLastTab(in: peer)
            board.releaseGlobally()
            browser.focusBrowserContent()
        }
        try await wait("Show the generated local folder") { !peer.isLoading && peer.orderingTask == nil && peer.rowsByURL[folder] != nil }
        peer.setFileSelection([folder])
        peer.dragDrop.selectionDidChange()
        try await wait("Observe the selected local directory") { peer.dragDrop.hasPreparedObjectForVerification(folder) }
        let sequence = 8_314
        try require(board.writeObjects([folder as NSURL]) && peer.dragDrop.registerSourceForVerification(sequence: sequence),
            "Register the checked local folder offer")
        let drop = FixtureDraggingInfo(board: board, source: peer.activeFileView, sequence: sequence, allowed: .copy)
        let move = FixtureDraggingInfo(board: board, source: peer.activeFileView, sequence: sequence, allowed: .move)
        try require(!browser.isActiveCommandPane
            && listing.tableView(listing.table, validateDrop: move, proposedRow: -1, proposedDropOperation: .on).isEmpty
            && listing.tableView(listing.table, validateDrop: drop, proposedRow: -1, proposedDropOperation: .on) == .copy
            && listing.tableView(listing.table, acceptDrop: drop, row: -1, dropOperation: .on)
            && workspace.activeBrowser === browser, "Accept the checked folder once in the inactive provider pane")
        try await wait("Show the verified uploaded folder") { settled() }
        try require(!listing.tableView(listing.table, acceptDrop: drop, row: -1, dropOperation: .on),
            "The completed folder offer was replayable")
    }

    actor GeneratedS3Upload {
        static let secondChild = Data([0x00, 0xbb, 0xff])
        let contents: Data
        let release = GeneratedUploadRelease()
        private(set) var submitted: [String] = []
        private(set) var streamedUploads = 0
        private var markers: [String: String] = [:]
        private let tag = "\"fixture-s3-created\""
        private let bucket = "generated-traverse-bucket", owner = "000000000001"
        private let markerHeader = "x-amz-meta-traverse-publication"
        private let includesPaneSource: Bool
        private let includesChecksumSource: Bool
        private let largeObjectSize = 96 << 20
        private let largeCopyName = "Large Copy.bin"
        private var sourceSize: Int { includesChecksumSource ? largeObjectSize : contents.count }
        private var checksum: String { Data(SHA256.hash(data: contents)).base64EncodedString() }
        private var sourceHeads = 0
        private(set) var sourceReads = 0
        private var changesVersionBeforeCopy = false

        init(contents: Data, includesPaneSource: Bool = false, includesChecksumSource: Bool = false) {
            self.contents = contents
            self.includesPaneSource = includesPaneSource
            self.includesChecksumSource = includesChecksumSource
        }

        func changeVersionBeforeCopy(_ enabled: Bool) {
            sourceHeads = 0
            changesVersionBeforeCopy = enabled
        }

        func send(_ request: URLRequest, limit: Int) async throws -> (Int, Data, [String: String]) {
            guard let url = request.url, let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  parts.host == "s3.us-east-1.amazonaws.com",
                  request.value(forHTTPHeaderField: "x-amz-expected-bucket-owner") == owner,
                  request.value(forHTTPHeaderField: "Authorization")?.contains("x-amz-expected-bucket-owner") == true
            else { throw Failure.invalid }
            if parts.percentEncodedPath == "/" + bucket {
                let grouped = parts.queryItems?.contains(.init(name: "delimiter", value: "/")) == true
                guard request.httpMethod == "GET", let prefix = parts.queryItems?.first(where: { $0.name == "prefix" })?.value,
                      ["Reviewed/", "Reviewed/Nested +/", "Reviewed/Nested +/Empty Folder/", "Reviewed/Nested +/Upload Folder/"].contains(prefix)
                else { throw Failure.invalid }
                let child = "Reviewed%2FNested%20%2B%2F"
                let newFolder = child + "Empty%20Folder%2F"
                let uploadFolder = child + "Upload%20Folder%2F"
                func object(_ key: String, size: Int) -> String {
                    "<Contents><Key>\(key)</Key><ETag>\(tag)</ETag><Size>\(size)</Size></Contents>"
                }
                func folder(_ key: String) -> String { "<CommonPrefixes><Prefix>\(key)</Prefix></CommonPrefixes>" }
                let rows: String, encoded: String
                switch prefix {
                case "Reviewed/":
                    encoded = "Reviewed%2F"
                    let source = includesPaneSource || includesChecksumSource ? object(encoded + "Pane%20Source.txt", size: sourceSize) : ""
                    let copy = markers[largeCopyName] == nil ? "" : object(encoded + "Large%20Copy.bin", size: largeObjectSize)
                    rows = folder(child) + source + copy
                case "Reviewed/Nested +/":
                    let representedFolder = includesPaneSource ? object(child, size: 0) : ""
                    rows = representedFolder + markers.keys.sorted().map { name in
                        if name == "Empty Folder/" { return folder(newFolder) }
                        if name == "Upload Folder/" { return folder(uploadFolder) }
                        if name.hasPrefix("Upload Folder/") { return "" }
                        let encoded = name == "Pane Source.txt" ? "Pane%20Source.txt" : name
                        let size = name == "Pane Source.txt" ? sourceSize : name == "Blank.txt" ? 0 : contents.count
                        return object(child + encoded, size: size)
                    }.joined()
                    encoded = child
                case "Reviewed/Nested +/Upload Folder/":
                    rows = markers.keys.filter { $0.hasPrefix("Upload Folder/") }.sorted().map { name in
                        let member = String(name.dropFirst("Upload Folder/".count))
                        let count = member.isEmpty ? 0 : member == "B.bin" ? Self.secondChild.count : contents.count
                        return object(uploadFolder + member, size: count)
                    }.joined()
                    encoded = uploadFolder
                default:
                    rows = markers["Empty Folder/"] == nil ? "" : object(newFolder, size: 0)
                    encoded = newFolder
                }
                let delimiter = grouped ? "<Delimiter>%2F</Delimiter>" : ""
                let body = """
                    <ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Name>\(bucket)</Name>
                    <Prefix>\(encoded)</Prefix>\(delimiter)<EncodingType>url</EncodingType>
                    <IsTruncated>false</IsTruncated>\(rows)</ListBucketResult>
                    """
                return (200, Data(body.utf8), [:])
            }
            if (includesPaneSource || includesChecksumSource) && parts.percentEncodedPath == "/" + bucket + "/Reviewed/Pane%20Source.txt" {
                guard parts.query == nil, request.value(forHTTPHeaderField: "If-Match") == tag else { throw Failure.invalid }
                if request.httpMethod == "HEAD" { sourceHeads += 1 }
                let headsBeforeReview = includesChecksumSource ? 1 : 2
                let version = changesVersionBeforeCopy && sourceHeads > headsBeforeReview ? "later-version" : "source+/="
                var headers = ["ETag": tag, "Content-Length": String(sourceSize), "x-amz-version-id": version]
                if includesChecksumSource {
                    guard request.httpMethod == "HEAD", request.value(forHTTPHeaderField: "x-amz-checksum-mode") == "ENABLED",
                          limit == 0, request.httpBody == nil else { throw Failure.invalid }
                    headers["x-amz-checksum-type"] = "FULL_OBJECT"
                    headers["x-amz-checksum-sha256"] = checksum
                    return (200, Data(), headers)
                }
                if request.httpMethod == "HEAD" && limit == 0 { return (200, Data(), headers) }
                guard request.httpMethod == "GET", limit == contents.count else { throw Failure.invalid }
                sourceReads += 1
                return (200, contents, headers)
            }
            let inOtherPane = includesPaneSource && parts.percentEncodedPath == "/" + bucket + "/Reviewed/Nested%20%2B/Pane%20Source.txt"
            if includesChecksumSource && (inOtherPane || parts.percentEncodedPath == "/" + bucket + "/Reviewed/Large%20Copy.bin") {
                let name = inOtherPane ? "Pane Source.txt" : largeCopyName
                guard parts.query == nil, request.httpBody == nil else { throw Failure.invalid }
                if request.httpMethod == "PUT" {
                    guard markers[name] == nil, limit == 16 << 10, request.value(forHTTPHeaderField: "If-None-Match") == "*",
                          request.value(forHTTPHeaderField: "x-amz-copy-source") == "/" + bucket + "/Reviewed/Pane%20Source.txt?versionId=source%2B%2F%3D",
                          request.value(forHTTPHeaderField: "x-amz-copy-source-if-match") == tag,
                          request.value(forHTTPHeaderField: "x-amz-source-expected-bucket-owner") == owner,
                          request.value(forHTTPHeaderField: "x-amz-checksum-algorithm") == "SHA256",
                          let marker = request.value(forHTTPHeaderField: markerHeader), UUID(uuidString: marker) != nil else { throw Failure.invalid }
                    submitted.append(name)
                    if inOtherPane { try await release.waitForRelease() }
                    markers[name] = marker
                    let body = "<CopyObjectResult xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\"><ETag>\(tag)</ETag></CopyObjectResult>"
                    return (200, Data(body.utf8), ["x-amz-copy-source-version-id": "source+/=", "x-amz-version-id": "checked-copy"])
                }
                guard request.httpMethod == "HEAD", limit == 0, request.value(forHTTPHeaderField: "x-amz-checksum-mode") == "ENABLED",
                      let marker = markers[name] else { throw Failure.invalid }
                return (200, Data(), ["ETag": tag, "Content-Length": String(largeObjectSize), "x-amz-version-id": "checked-copy",
                    markerHeader: marker, "x-amz-checksum-type": "FULL_OBJECT", "x-amz-checksum-sha256": checksum])
            }
            let base = "/" + bucket + "/Reviewed/Nested%20%2B/"
            guard parts.percentEncodedPath.hasPrefix(base), parts.query == nil,
                  let name = parts.percentEncodedPath.dropFirst(base.count).removingPercentEncoding,
                  ["Verified.txt", "Unconfirmed.txt", "Duplicate.txt", "Blank.txt", "Empty Folder/", "A.txt", "B.bin",
                   "Upload Folder/", "Upload Folder/A.txt", "Upload Folder/B.bin"].contains(name)
                    || includesPaneSource && name == "Pane Source.txt" else { throw Failure.invalid }
            let bytes = name.hasSuffix("/") || name == "Blank.txt" ? Data() : name.hasSuffix("B.bin") ? Self.secondChild : contents
            if request.httpMethod == "PUT" {
                guard markers[name] == nil,
                      request.value(forHTTPHeaderField: "If-None-Match") == "*",
                      let marker = request.value(forHTTPHeaderField: markerHeader), UUID(uuidString: marker) != nil
                else { throw Failure.invalid }
                if name == "Duplicate.txt" {
                    guard request.httpBody == nil, limit == 16 << 10,
                          request.value(forHTTPHeaderField: "x-amz-copy-source") == "/" + bucket + "/Reviewed/Nested%20%2B/Verified.txt",
                          request.value(forHTTPHeaderField: "x-amz-copy-source-if-match") == tag,
                          request.value(forHTTPHeaderField: "x-amz-source-expected-bucket-owner") == owner,
                          request.value(forHTTPHeaderField: "x-amz-metadata-directive") == "REPLACE",
                          request.value(forHTTPHeaderField: "x-amz-tagging-directive") == "REPLACE",
                          request.value(forHTTPHeaderField: "x-amz-object-annotation-directive") == "EXCLUDE",
                          markers["Verified.txt"] != nil else { throw Failure.invalid }
                    submitted.append(name)
                    markers[name] = marker
                    return (200, Data("<CopyObjectResult xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\"><ETag>\(tag)</ETag></CopyObjectResult>".utf8), [:])
                }
                if includesPaneSource && name == "Pane Source.txt" {
                    guard request.httpBody == nil, limit == 16 << 10,
                          request.value(forHTTPHeaderField: "x-amz-copy-source") == "/" + bucket + "/Reviewed/Pane%20Source.txt?versionId=source%2B%2F%3D",
                          request.value(forHTTPHeaderField: "x-amz-copy-source-if-match") == tag,
                          request.value(forHTTPHeaderField: "x-amz-source-expected-bucket-owner") == owner,
                          request.value(forHTTPHeaderField: "x-amz-metadata-directive") == "REPLACE",
                          request.value(forHTTPHeaderField: "x-amz-tagging-directive") == "REPLACE",
                          request.value(forHTTPHeaderField: "x-amz-object-annotation-directive") == "EXCLUDE" else { throw Failure.invalid }
                    submitted.append(name)
                    try await release.waitForRelease()
                    markers[name] = marker
                    let copy = "<CopyObjectResult xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\"><ETag>\(tag)</ETag></CopyObjectResult>"
                    return (200, Data(copy.utf8), ["x-amz-copy-source-version-id": "source+/="])
                }
                let sha = Data(SHA256.hash(data: bytes))
                let staged = bytes.count > S3UploadSource.maximumSingleFileBytes
                guard limit == 0, request.value(forHTTPHeaderField: "x-amz-checksum-sha256") == sha.base64EncodedString()
                else { throw Failure.invalid }
                if staged {
                    guard request.httpBody == nil, let stream = request.httpBodyStream,
                          request.value(forHTTPHeaderField: "Content-Length") == String(bytes.count),
                          request.value(forHTTPHeaderField: "x-amz-content-sha256") == sha.map({ String(format: "%02x", $0) }).joined(),
                          request.value(forHTTPHeaderField: "Authorization")?.contains("content-length") == true,
                          OperationAccessRecoveryVerification.matchesStream(stream, count: bytes.count, digest: sha) else { throw Failure.invalid }
                    streamedUploads += 1
                } else if request.httpBody != bytes { throw Failure.invalid }
                submitted.append(name)
                if name == "Verified.txt" { try await release.waitForRelease() }
                markers[name] = marker
                var reply = ["ETag": tag]
                if staged { reply["x-amz-checksum-sha256"] = sha.base64EncodedString() }
                return name == "Unconfirmed.txt" ? (503, Data(), [:]) : (200, Data(), reply)
            }
            guard let marker = markers[name] else { return (404, Data(), [:]) }
            var headers = ["ETag": tag, "Content-Length": String(bytes.count), markerHeader: marker]
            if bytes.count > S3UploadSource.maximumSingleFileBytes {
                guard request.httpMethod == "HEAD", limit == 0, request.value(forHTTPHeaderField: "x-amz-checksum-mode") == "ENABLED"
                else { throw Failure.invalid }
                headers["x-amz-checksum-sha256"] = checksum
                headers["x-amz-checksum-type"] = "FULL_OBJECT"
                return (200, Data(), headers)
            }
            if request.httpMethod == "HEAD", limit == 0 { return (200, Data(), headers) }
            guard request.httpMethod == "GET", limit == bytes.count, request.value(forHTTPHeaderField: "If-Match") == tag
            else { throw Failure.invalid }
            return (200, bytes, headers)
        }

    }

    nonisolated static func matchesStream(_ stream: InputStream, count: Int, digest: Data) -> Bool {
        stream.open()
        defer { stream.close() }
        var buffer = [UInt8](repeating: 0, count: 64 << 10), seen = 0, found = SHA256()
        while seen < count {
            let amount = stream.read(&buffer, maxLength: min(buffer.count, count - seen))
            guard amount > 0 else { return false }
            found.update(data: Data(buffer.prefix(amount)))
            seen += amount
        }
        return stream.read(&buffer, maxLength: 1) == 0 && Data(found.finalize()) == digest
    }

    static func verifyS3ChecksummedDuplicate(in browser: BrowserViewController, root: URL) async throws {
        let wire = GeneratedS3Upload(contents: Data("Generated remote checksum evidence".utf8), includesChecksumSource: true)
        let host = try S3BucketTarget(endpoint: "https://s3.us-east-1.amazonaws.com", bucket: "generated-traverse-bucket",
            prefix: "Reviewed", region: "us-east-1", expectedBucketOwner: "000000000001", service: .amazon)
        let access = try S3AccessKey(id: "generated-access", secret: "generated-secret", sessionToken: "")
        let session = S3BucketSession(generatedRequest: { try await wire.send($0, limit: $1) })
        let page = try await session.connect(to: host, using: access)
        try require(ApplicationS3Bucket.shared.installGenerated(session, page: page, in: browser), "Open a generated Amazon S3 tab")
        let tab = browser.activeID
        guard let owner = browser.currentS3BucketTab, let chosen = page.items.firstIndex(where: { $0.name == "Pane Source.txt" })
        else { throw Failure.invalid }
        owner.uploadHistoryForVerification = .init(stateDirectory: root.appendingPathComponent("state"))
        owner.listing.selectSourceIndex(chosen)
        browser.focusBrowserContent()
        let action = #selector(BrowserViewController.duplicateSelection(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let item = BrowserMenus.commandItem(action, in: menu) else { throw Failure.missingButton }
        func present() async throws -> NSView {
            try require(browser.validateMenuItem(item) && NSApp.sendAction(action, to: browser, from: item),
                "Offer a server duplicate of the selected larger object")
            try await wait("Show the larger S3 copy review") { browser.viewIfLoaded?.window?.attachedSheet?.contentView != nil }
            guard let view = browser.viewIfLoaded?.window?.attachedSheet?.contentView else { throw Failure.missingButton }
            return view
        }
        guard let cancel = find("Cancel", in: try await present()) else { throw Failure.missingButton }
        cancel.performClick(nil)
        try await wait("Cancel the larger S3 copy") { !owner.isLoading }
        try require(await wire.submitted.isEmpty, "Cancel submitted an Amazon S3 request")
        let review = try await present()
        guard let name = UIVerification.viewTree(from: review).compactMap({ $0 as? NSTextField })
            .first(where: { $0.accessibilityLabel() == "New object name" }), let confirm = find("Create Copy", in: review)
        else { throw Failure.missingButton }
        name.stringValue = "Large Copy.bin"
        name.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: name))
        confirm.performClick(nil)
        try await wait("Show the checked larger copy") {
            !owner.isLoading && owner.page?.items.contains { $0.name == "Large Copy.bin" && $0.byteCount == 96 << 20 } == true
        }
        try require(await wire.submitted == ["Large Copy.bin"], "The checked S3 copy submitted more than once")
        try require(await wire.sourceReads == 0 && owner.page?.items.contains { $0.id == page.items[chosen].id || $0.name == "Pane Source.txt" } == true,
            "The checked S3 copy read the object body or lost its original")
        browser.closeTab(id: tab)
        await ApplicationS3Bucket.shared.closeAndDrain()
        try require(!ApplicationS3Bucket.shared.hasManagedSession, "The checked S3 duplicate did not drain")
    }

    static func verifyS3SiblingPaneCopy(in browser: BrowserViewController, root: URL, usingServerChecksum: Bool = false) async throws {
        guard let workspace = browser.workspace else { throw Failure.invalid }
        let bytes = Data("Generated checked S3 pane copy.\n".utf8)
        let aws = GeneratedS3Upload(contents: bytes, includesPaneSource: true, includesChecksumSource: usingServerChecksum)
        let session = S3BucketSession(generatedRequest: { try await aws.send($0, limit: $1) })
        let target = try S3BucketTarget(endpoint: "", bucket: "generated-traverse-bucket", prefix: "Reviewed",
            region: "us-east-1", expectedBucketOwner: "000000000001", service: .amazon)
        let key = try S3AccessKey(id: "generated-key", secret: "generated-secret", sessionToken: "")
        let start = try await session.connect(to: target, using: key)
        let receivingSession = S3BucketSession(generatedRequest: { try await aws.send($0, limit: $1) })
        let initialReceiver = try await receivingSession.connect(to: target, using: key)
        try require(!initialReceiver.canReceiveCopy(from: start), "The S3 copy receiver accepted the same folder")
        let other = S3BucketSession(generatedRequest: { try await aws.send($0, limit: $1) })
        let otherKey = try S3AccessKey(id: "different-key", secret: "generated-secret", sessionToken: "")
        let otherStart = try await other.connect(to: target, using: otherKey)
        await other.disconnect()
        try require(ApplicationS3Bucket.shared.installGenerated(session, page: start, in: browser), "Could not open the S3 source")
        guard let source = browser.currentS3BucketTab,
              let index = source.page?.items.firstIndex(where: { $0.name == "Pane Source.txt" }) else { throw Failure.invalid }
        let size = usingServerChecksum ? Int64(96 << 20) : Int64(bytes.count)
        workspace.activate(browser, focus: false)
        let directory = root.appendingPathComponent("source", isDirectory: true)
        try require(workspace.splitActive(at: .trailing, showing: .directory(directory)), "Could not open the receiving S3 pane")
        let peer = workspace.activeBrowser, local = peer.activeID
        peer.permitsBackgroundVerification = true
        try require(ApplicationS3Bucket.shared.installGenerated(receivingSession, page: initialReceiver, in: peer),
            "Could not install the receiving S3 folder")
        let receivingTab = peer.activeID
        guard let receiver = peer.currentS3BucketTab,
              let folderIndex = receiver.page?.items.firstIndex(where: { $0.isFolder }) else { throw Failure.invalid }
        receiver.table.selectRowIndexes(.init(integer: folderIndex), byExtendingSelection: false)
        receiver.activateSelection()
        try await wait("Open the checked S3 receiving folder") { receiver.page?.prefix == "Reviewed/Nested +/" && !receiver.isLoading }
        guard let opened = receiver.page else { throw Failure.invalid }
        try require(opened.canReceiveCopy(from: start) && !opened.canReceiveCopy(from: otherStart),
            "The S3 pane copy did not enforce the matching access-key identity")
        let state = root.appendingPathComponent("s3-sibling-activity", isDirectory: true)
        try await PrivateStateDirectory(directory: state).prepare()
        let history = S3UploadHistory(stateDirectory: state)
        receiver.uploadHistoryForVerification = history
        workspace.activate(browser, focus: false)
        source.table.selectRowIndexes(.init(integer: index), byExtendingSelection: false)
        let action = #selector(BrowserViewController.copyToOtherPane(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let item = BrowserMenus.commandItem(action, in: menu), item.title == "Copy to Amazon S3 Pane…",
              browser.validateMenuItem(item), source.table.contextMenuProvider?()?.item(withTitle: item.title) != nil
        else { throw Failure.missingButton }
        let prior = browser.operationNamePrompt
        defer { browser.operationNamePrompt = prior }
        browser.operationNamePrompt = { _, _ in nil }
        try require(NSApp.sendAction(action, to: browser, from: item), "Could not enter Copy to Amazon S3 Pane")
        try await wait("Cancel Amazon S3 pane copy") { !source.isLoading }
        browser.operationNamePrompt = { _, name in peer.selectTab(local); return name }
        browser.copyToOtherPane(nil)
        try await wait("Refuse the retired S3 pane") { !source.isLoading && peer.activeID == local }
        let earlyRequests = await aws.submitted, earlySourceReads = await aws.sourceReads
        try require(earlyRequests.isEmpty && earlySourceReads == 0, "Cancellation or stale destination read or wrote an object")
        peer.selectTab(receivingTab)
        try await wait("Return to the checked S3 folder") { receiver.page?.prefix == "Reviewed/Nested +/" && !receiver.isLoading }
        workspace.activate(browser, focus: false)
        browser.operationNamePrompt = { _, name in name }
        await aws.changeVersionBeforeCopy(true)
        browser.copyToOtherPane(nil)
        try await wait("Refuse the changed S3 version") { !source.isLoading && !receiver.isLoading }
        let refusedRequests = await aws.submitted, refusedReads = await aws.sourceReads
        guard let before = receiver.page else { throw Failure.invalid }
        let refusedRecords = try await receivingSession.pendingUploads(in: before, history: history)
        try require(refusedRequests.isEmpty && refusedReads == (usingServerChecksum ? 0 : 1) && refusedRecords.isEmpty,
            "The late changed source version could still submit or leave an unresolved receipt")
        await aws.changeVersionBeforeCopy(false)
        browser.copyToOtherPane(nil)
        try await wait("Show the receiving Amazon S3 activity") { source.isLoading && receiver.transferProgress?.total == 1 }
        await aws.release.release()
        try await wait("Show the verified sibling copy") {
            !source.isLoading && !receiver.isLoading && receiver.page?.items.first?.byteCount == size
                && receiver.page?.items.map(\.name) == ["Pane Source.txt"]
        }
        let requests = await aws.submitted, sourceReads = await aws.sourceReads
        guard let after = receiver.page else { throw Failure.invalid }
        let records = try await receivingSession.pendingUploads(in: after, history: history)
        try require(requests == ["Pane Source.txt"] && sourceReads == (usingServerChecksum ? 0 : 2) && records.isEmpty
            && source.page?.id == start.id && source.page?.items.contains(where: { $0.name == "Pane Source.txt" }) == true,
            "The copy did not independently verify one new object while keeping the selected original")
    }
}
#endif
