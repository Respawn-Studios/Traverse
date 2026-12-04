#if DEBUG
import AppKit
@_spi(ApplicationOwnership) @_spi(Qualification) import CloudStorage
@_spi(ApplicationOwnership) import ExplorerCore
import FileOperations
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage
@_spi(ApplicationOwnership) @_spi(Qualification) import NetworkStorage

@MainActor enum S3ProviderVersionVerification {
    static func backblaze(in browser: BrowserViewController, root: URL) async throws {
        try await readOnlyHistory(.backblaze, in: browser, root: root)
        try await readOnlyHistory(.digitalOcean, in: browser, root: root)
    }

    static func readOnlyHistory(_ provider: S3ObjectStorageService, in browser: BrowserViewController, root: URL) async throws {
        let originalTab = browser.activeID
        let action = #selector(BrowserViewController.showS3VersionHistory(_:))
        for service in [provider, .compatible] {
            let wire = VersionWire(provider: provider)
            let session = S3BucketSession(allowingServerChanges: false,
                generatedRequest: { try await wire.send($0, limit: $1) })
            let target = try S3BucketTarget(endpoint: service == .compatible ? "https://" + wire.host : "",
                bucket: VersionWire.bucket, prefix: "Chosen+Folder", region: wire.region, service: service)
            let page = try await session.connect(to: target, using: generatedKey())
            try UIVerification.require(ApplicationS3Bucket.shared.installGenerated(session, page: page, in: browser),
                "Open the generated object-storage tab")
            guard let owner = browser.currentS3BucketTab else {
                throw UIVerification.Failure(message: "Missing generated object-storage tab")
            }
            let tab = browser.activeID
            browser.focusBrowserContent()
            owner.table.deselectAll(nil)
            let menu = BrowserMenus.menu(.file, target: browser)
            let item = BrowserMenus.commandItem(action, in: menu)
            let passiveReads = await (wire.historyLists, wire.checkedHeads, wire.latestLists)
            try UIVerification.require(passiveReads == (0, 0, 0) && !owner.canBrowseVersions,
                "Passive menu discovery or an unselected file opened Version History")

            owner.listing.selectSourceIndex(0)
            try UIVerification.require(page.items.first?.name == VersionWire.filename && owner.canDownload,
                "The generated selected file did not retain its escaped key")
            if service == provider {
                guard let item else { throw UIVerification.Failure(message: "Missing \(provider.name) Version History") }
                try await checkReadOnlyChooser(owner, provider: provider, in: browser, menuItem: item, wire: wire, root: root)
            } else {
                let unsupportedMenu = BrowserMenus.menu(.file, target: browser)
                try UIVerification.require(item == nil && BrowserMenus.commandItem(action, in: unsupportedMenu) == nil
                    && !owner.canBrowseVersions && owner.table.contextMenuProvider?()?.item(withTitle: "Version History…") == nil,
                    "A generic session on the same host inherited provider Version History")
                _ = NSApp.sendAction(action, to: browser, from: nil)
                let refusedReads = await (wire.historyLists, wire.checkedHeads, wire.latestLists, wire.refusals)
                try UIVerification.require(!owner.isLoading && refusedReads == (0, 0, 0, 0),
                    "The unsupported provider action reached the request owner")
            }
            browser.closeTab(id: tab)
            await ApplicationS3Bucket.shared.closeAndDrain()
            try UIVerification.require(browser.activeID == originalTab, "Return to the original tab")
        }
    }

    private static func checkReadOnlyChooser(_ owner: S3BucketTabController, provider: S3ObjectStorageService,
        in browser: BrowserViewController, menuItem: NSMenuItem, wire: VersionWire, root: URL) async throws {
        let action = #selector(BrowserViewController.showS3VersionHistory(_:))
        let blocked = [
            #selector(BrowserViewController.copyEarlierS3Version(_:)),
            #selector(BrowserViewController.reviewS3EarlierVersionActivity(_:)),
            #selector(BrowserViewController.showS3ObjectTags(_:)),
            #selector(BrowserViewController.showS3ObjectLockStatus(_:))
        ]
        let fileMenu = BrowserMenus.menu(.file, target: browser)
        try UIVerification.require(browser.validateMenuItem(menuItem) && owner.canBrowseVersions
            && !owner.offersFileUpload && !owner.canReviewDeletedObjects && !owner.canReviewArchiveRestores
            && blocked.allSatisfy { BrowserMenus.commandItem($0, in: fileMenu) == nil }
            && owner.table.contextMenuProvider?()?.item(withTitle: "Version History…") != nil,
            "The provider menu did not isolate the read-only version actions")
        let editors = ApplicationLocalTextEditors.shared
        let previousEngine = browser.recoverableFileOperations
        let state = root.appendingPathComponent("state", isDirectory: true)
        let copy = root.appendingPathComponent("\(provider.name) Earlier Draft.txt")
        browser.recoverableFileOperations = RecoverableFileOperations(journalDirectory: state.appendingPathComponent("history"),
            protecting: [state], activity: ApplicationFileActivity.beginOperation)
        var inspected: Bool?, opensDraft = false, choices = 0
        var inspection = "No chooser opened"
        editors.previewCopyDestinationForVerification = { _, _ in
            choices += 1
            return .init(directory: root, name: copy.lastPathComponent, access: FileAccessLifetimes(leases: []))
        }
        owner.versionChoiceForVerification = { history, view in
            let buttons = UIVerification.viewTree(from: view).compactMap { $0 as? NSButton }
            let titles = Set(buttons.filter(\.isEnabled).map(\.title))
            let rowsAreReadOnly = history.entries.count == 1 && !history.isIncomplete && history.canCompareCurrentText
                && history.entries.allSatisfy {
                    $0.canReadText && $0.canDownload && !$0.canCopyToNewObject && !history.canOfferEarlierTextPromotion($0.id)
                }
            let titleMatches = view.window?.title == "\(provider.name) Version History"
            let offersDraft = buttons.contains { $0.title == "Open as an editable local draft" && $0.isEnabled && $0.state == .off }
            inspection = "read-only rows=\(rowsAreReadOnly), title matches=\(titleMatches), editable draft=\(offersDraft), buttons=\(titles.sorted())"
            inspected = rowsAreReadOnly && titleMatches
                && titles.isSuperset(of: ["Open Version", "Compare to Current", "Download Version…"])
                && buttons.allSatisfy { $0.title != "Make Earlier Version Current…" }
                && offersDraft
            return opensDraft ? history.entries.first.map { .init(id: $0.id, opensEditableDraft: true) } : nil
        }
        defer {
            owner.versionChoiceForVerification = nil
            editors.previewCopyDestinationForVerification = nil
            browser.recoverableFileOperations = previousEngine
        }
        try UIVerification.require(NSApp.sendAction(action, to: browser, from: menuItem), "Open \(provider.name) Version History")
        try await UIVerification.waitUntil("Read the provider version choices") { !owner.isLoading && inspected != nil }
        let requests = await (wire.historyLists, wire.checkedHeads, wire.earlierBodies, wire.refusals)
        try UIVerification.require(inspected == true && choices == 0 && requests == (1, 2, 0, 0),
            "\(provider.name) Version History failed with \(inspection) and request totals \(requests)")

        let originalPage = owner.page?.id
        inspected = nil
        opensDraft = true
        try UIVerification.require(NSApp.sendAction(action, to: browser, from: menuItem), "Choose the earlier local draft")
        try await UIVerification.waitUntil("Write the exact earlier local draft") { !owner.isLoading && inspected != nil }
        let finished = await (wire.historyLists, wire.checkedHeads, wire.earlierHeads, wire.earlierBodies, wire.refusals)
        try UIVerification.require(choices == 1 && owner.page?.id == originalPage
            && owner.notice?.contains("Saved a local copy.") == true && finished == (2, 6, 2, 1, 0),
            "Opening the checked local draft changed the provider page or used unchecked requests")
        try UIVerification.require(await wire.latestLists == (provider == .wasabi ? 2 : 0),
            "The local draft did not use the provider's exact current-version checks")
        let saved = try await Task.detached { try Data(contentsOf: copy) }.value
        try UIVerification.require(saved == VersionWire.earlierBytes, "The local draft did not contain the selected version")
    }

    static func scaleway(in browser: BrowserViewController) async throws {
        let wire = ScalewayWire()
        let session = S3BucketSession(allowingServerChanges: false,
            generatedRequest: { try await wire.send($0, limit: $1) })
        let target = try S3BucketTarget(endpoint: "", bucket: ScalewayWire.bucket, prefix: "", region: "nl-ams", service: .scaleway)
        let page = try await session.connectScaleway(to: target, using: generatedKey(), projectID: ScalewayWire.project)
        try UIVerification.require(ApplicationS3Bucket.shared.installGenerated(session, page: page, in: browser),
            "Open a manually scoped Scaleway project bucket")
        guard let owner = browser.currentS3BucketTab, let folder = page.items.first?.folder else {
            throw UIVerification.Failure(message: "Missing the generated Scaleway bucket or child")
        }
        let tab = browser.activeID
        var alert: NSAlert?
        owner.metadataAlertForVerification = { alert = $0 }
        defer { owner.metadataAlertForVerification = nil }
        browser.focusBrowserContent()
        browser.renderS3BucketStatus()
        let action = #selector(BrowserViewController.checkScalewayBucketVersioning(_:))
        let menu = BrowserMenus.menu(.go, target: browser)
        guard let item = BrowserMenus.commandItem(action, in: menu) else {
            throw UIVerification.Failure(message: "Missing the Scaleway versioning command")
        }
        try UIVerification.require(await wire.versionReads == 0 && browser.validateMenuItem(item)
            && owner.table.contextMenuProvider?()?.item(withTitle: "Check Bucket Versioning…") != nil
            && !page.canUpload && !page.canUploadScalewayFile && !owner.offersFileUpload,
            "The root versioning offer made a passive request or introduced a write")
        try UIVerification.require(NSApp.sendAction(action, to: browser, from: item), "Dispatch the Scaleway versioning check")
        try await UIVerification.waitUntil("Scaleway reported enabled versioning") { !owner.isLoading && alert != nil }
        try UIVerification.require(alert?.messageText == "Scaleway Bucket Versioning" && alert?.buttons.map(\.title) == ["Done"]
            && alert?.informativeText.contains("“\(ScalewayWire.bucket)”") == true
            && alert?.informativeText.contains("Status · Enabled") == true,
            "The Scaleway report did not display the checked bucket and read-only state")
        alert = nil
        try UIVerification.require(NSApp.sendAction(action, to: browser, from: item), "Recheck Scaleway bucket versioning")
        try await UIVerification.waitUntil("Scaleway versioning unreported") { !owner.isLoading && alert != nil }
        try UIVerification.require(alert?.informativeText.contains("Status · Unreported") == true,
            "Scaleway access denial was not shown as unreported")
        alert = nil

        browser.navigate(to: .s3Bucket(folder))
        try await UIVerification.waitUntil("Enter the generated Scaleway prefix") {
            !owner.isLoading && owner.page?.prefix == "Nested/"
        }
        let nested = BrowserMenus.menu(.go, target: browser)
        try UIVerification.require(BrowserMenus.commandItem(action, in: nested) == nil && !browser.validateMenuItem(item)
            && owner.table.contextMenuProvider?()?.item(withTitle: "Check Bucket Versioning…") == nil,
            "A child prefix retained the bucket-root versioning command")
        _ = NSApp.sendAction(action, to: browser, from: item)
        let observed = await (wire.versionReads, wire.projectLists, wire.childLists, wire.refusals)
        try UIVerification.require(!owner.isLoading && alert == nil && observed == (2, 4, 1, 0),
            "A retired command, passive menu or transport sent an unexpected request")
        browser.closeTab(id: tab)
        await ApplicationS3Bucket.shared.closeAndDrain()
    }

    static func backblazeLifecycle(in browser: BrowserViewController) async throws {
        let originalTab = browser.activeID
        let action = #selector(BrowserViewController.checkBackblazeBucketLifecycle(_:))
        for service in [S3ObjectStorageService.backblaze, .compatible] {
            let wire = BackblazeLifecycleWire()
            let session = S3BucketSession(allowingServerChanges: false, generatedRequest: { try await wire.send($0, limit: $1) })
            let target = try S3BucketTarget(endpoint: service == .compatible ? "https://s3.us-west-004.backblazeb2.com" : "",
                bucket: BackblazeLifecycleWire.bucket, prefix: "", region: "us-west-004", service: service)
            let page = try await session.connect(to: target, using: generatedKey())
            try UIVerification.require(ApplicationS3Bucket.shared.installGenerated(session, page: page, in: browser),
                "Open the generated lifecycle bucket")
            guard let owner = browser.currentS3BucketTab, let folder = page.items.first?.folder else {
                throw UIVerification.Failure(message: "Missing the generated lifecycle bucket or child")
            }
            let tab = browser.activeID
            var alert: NSAlert?
            owner.metadataAlertForVerification = { alert = $0 }
            defer { owner.metadataAlertForVerification = nil }
            browser.focusBrowserContent()
            let menu = BrowserMenus.menu(.go, target: browser)
            let item = BrowserMenus.commandItem(action, in: menu)
            let context = owner.table.contextMenuProvider?()?.item(withTitle: "Check Lifecycle Rules…")
            try UIVerification.require(await wire.lifecycleReads == 0 && !owner.offersFileUpload && !owner.offersBucketSettings,
                "Passive lifecycle admission made a request, offered a write, or inherited Amazon settings")
            if service == .backblaze {
                guard let item else { throw UIVerification.Failure(message: "Missing the Backblaze B2 lifecycle action") }
                try UIVerification.require(browser.validateMenuItem(item) && context != nil, "Offer the lifecycle check at the exact B2 root")
                for expected in [["Hide current files · 1", "Delete earlier versions · 1", "Remove orphaned delete markers · 1",
                                  "Cancel unfinished large file uploads · 1"], ["no lifecycle configuration"], ["configuration unavailable"]] {
                    alert = nil
                    try UIVerification.require(NSApp.sendAction(action, to: browser, from: item), "Dispatch the Backblaze lifecycle check")
                    try await UIVerification.waitUntil("Read the checked lifecycle response") { !owner.isLoading && alert != nil }
                    try UIVerification.require(alert?.messageText == "Backblaze B2 Lifecycle Rules" && alert?.buttons.map(\.title) == ["Done"]
                        && expected.allSatisfy { alert?.informativeText.contains($0) == true }
                        && alert?.informativeText.contains("Private Prefix") == false && alert?.informativeText.contains("Private Rule") == false,
                        "The native lifecycle response lost its provider meanings or included rule names or paths")
                }
                alert = nil
                await wire.beforeFourthResponse { [weak browser] in browser?.navigate(to: .s3Bucket(folder)) }
                try UIVerification.require(NSApp.sendAction(action, to: browser, from: item), "Start a lifecycle check before changing folders")
                try await UIVerification.waitUntil("Open the child while retiring the old lifecycle reply") {
                    !owner.isLoading && owner.page?.prefix == "Nested/"
                }
                let nested = BrowserMenus.menu(.go, target: browser)
                try UIVerification.require(alert == nil && BrowserMenus.commandItem(action, in: nested) == nil
                    && !browser.validateMenuItem(item) && owner.table.contextMenuProvider?()?.item(withTitle: "Check Lifecycle Rules…") == nil,
                    "A child visit retained the root command or received its late report")
                _ = NSApp.sendAction(action, to: browser, from: item)
                let reads = await (wire.lifecycleReads, wire.childLists, wire.refusals)
                try UIVerification.require(!owner.isLoading && reads == (4, 1, 0), "Only the four reviewed root checks may contact the lifecycle API")
            } else {
                try UIVerification.require(item == nil && context == nil, "A generic session on the same endpoint inherited the B2 check")
                _ = NSApp.sendAction(action, to: browser, from: nil)
                let reads = await (wire.lifecycleReads, wire.refusals)
                try UIVerification.require(!owner.isLoading && reads == (0, 0), "The generic command reached the B2 reader")
            }
            browser.closeTab(id: tab)
            await ApplicationS3Bucket.shared.closeAndDrain()
            try UIVerification.require(browser.activeID == originalTab, "Return from the generated lifecycle tab")
        }
    }

    private static func generatedKey() throws -> S3AccessKey {
        try .init(id: "generated-key", secret: "generated-secret", sessionToken: "")
    }

    private actor VersionWire {
        static let bucket = "generated-version-history"
        static let filename = "Agenda + % résumé.txt"
        static let earlierBytes = Data("Prior note\n".utf8)
        private static let encodedPrefix = "Chosen%2BFolder%2F"
        private static let encodedFilename = "Agenda%20%2B%20%25%20r%C3%A9sum%C3%A9.txt"
        let host: String
        let region: String
        private let requiresCondition: Bool
        private let checksLatest: Bool
        private(set) var historyLists = 0
        private(set) var checkedHeads = 0
        private(set) var latestLists = 0
        private(set) var earlierHeads = 0
        private(set) var earlierBodies = 0
        private(set) var refusals = 0

        init(provider: S3ObjectStorageService) {
            requiresCondition = provider != .backblaze
            checksLatest = provider == .wasabi
            switch provider {
            case .digitalOcean: (host, region) = ("nyc3.digitaloceanspaces.com", "nyc3")
            case .wasabi: (host, region) = ("s3.us-east-2.wasabisys.com", "us-east-2")
            default: (host, region) = ("s3.us-west-004.backblazeb2.com", "us-west-004")
            }
        }

        func send(_ request: URLRequest, limit: Int) throws -> (Int, Data, [String: String]) {
            guard let route = request.url.flatMap({ URLComponents(url: $0, resolvingAgainstBaseURL: false) }),
                  route.scheme == "https", route.host == host, request.httpBody == nil,
                  request.value(forHTTPHeaderField: "Authorization")?.contains("Credential=generated-key/") == true else { throw reject() }
            let root = "/" + Self.bucket, encodedKey = Self.encodedPrefix + Self.encodedFilename
            let tag = #""current-tag""#
            let condition = request.value(forHTTPHeaderField: "If-Match")
            if request.httpMethod == "HEAD", route.percentEncodedPath == root + "/Chosen%2BFolder/" + Self.encodedFilename,
               route.percentEncodedQuery == nil, limit == 0 {
                guard condition == (requiresCondition ? tag : nil) else { throw reject() }
                checkedHeads += 1
                return (200, Data(), ["ETag": tag, "Content-Length": "14", "x-amz-version-id": "current+1/="])
            }
            if route.percentEncodedPath == root + "/Chosen%2BFolder/" + Self.encodedFilename,
               route.percentEncodedQuery == "versionId=earlier%2B1%2F%3D" {
                let bytes = Self.earlierBytes
                let headers = ["ETag": #""earlier-tag""#, "Content-Length": String(bytes.count), "x-amz-version-id": "earlier+1/="]
                guard condition == (requiresCondition ? headers["ETag"] : nil) else { throw reject() }
                if request.httpMethod == "HEAD", limit == 0 {
                    earlierHeads += 1
                    return (200, Data(), headers)
                }
                if request.httpMethod == "GET", limit == bytes.count {
                    earlierBodies += 1
                    return (200, bytes, headers)
                }
                throw reject()
            }
            guard request.httpMethod == "GET", condition == nil else { throw reject() }
            let versionListPath = requiresCondition ? root : root + "/"
            let current = """
                <Version><Key>\(encodedKey)</Key><VersionId>current+1/=</VersionId><IsLatest>true</IsLatest>
                <LastModified>2026-11-25T10:00:00Z</LastModified><ETag>\(tag)</ETag><Size>14</Size><StorageClass>STANDARD</StorageClass></Version>
                """
            if checksLatest, route.percentEncodedPath == versionListPath, limit == 16 << 10,
               route.percentEncodedQuery == "encoding-type=url&max-keys=1&prefix=\(encodedKey)&versions=" {
                latestLists += 1
                return S3ProviderVersionVerification.xml("""
                    <ListVersionsResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Name>\(Self.bucket)</Name>
                    <Prefix>\(encodedKey)</Prefix><EncodingType>url</EncodingType><IsTruncated>true</IsTruncated>
                    <NextKeyMarker>\(encodedKey)</NextKeyMarker><NextVersionIdMarker>current+1/=</NextVersionIdMarker>
                    \(current)</ListVersionsResult>
                    """)
            }
            if route.percentEncodedPath == versionListPath, route.percentEncodedQuery ==
                "encoding-type=url&max-keys=100&prefix=\(encodedKey)&versions=" {
                historyLists += 1
                return S3ProviderVersionVerification.xml("""
                    <ListVersionsResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Name>\(Self.bucket)</Name>
                    <Prefix>\(encodedKey)</Prefix><EncodingType>url</EncodingType><IsTruncated>false</IsTruncated>
                    \(current)
                    <Version><Key>\(encodedKey)</Key><VersionId>earlier+1/=</VersionId><IsLatest>false</IsLatest>
                    <LastModified>2026-11-24T10:00:00Z</LastModified><ETag>"earlier-tag"</ETag><Size>11</Size>
                    \(requiresCondition ? "<StorageClass>STANDARD</StorageClass>" : "")</Version>
                    </ListVersionsResult>
                    """)
            }
            let query = route.queryItems ?? []
            guard route.percentEncodedPath == root, query.contains(.init(name: "prefix", value: "Chosen+Folder/")),
                  query.contains(.init(name: "list-type", value: "2")) else { throw reject() }
            return S3ProviderVersionVerification.xml("""
                <ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Name>\(Self.bucket)</Name>
                <Prefix>\(Self.encodedPrefix)</Prefix><Delimiter>%2F</Delimiter><EncodingType>url</EncodingType><IsTruncated>false</IsTruncated>
                <Contents><Key>\(encodedKey)</Key><ETag>\(tag)</ETag><Size>14</Size></Contents></ListBucketResult>
                """)
        }

        private func reject() -> S3Failure {
            refusals += 1
            return .unexpectedReply
        }
    }

    private actor BackblazeLifecycleWire {
        static let bucket = "generated-b2-lifecycle"
        private(set) var lifecycleReads = 0
        private(set) var childLists = 0
        private(set) var refusals = 0
        private var leaveRoot: (@MainActor @Sendable () -> Void)?

        func beforeFourthResponse(_ retire: @escaping @MainActor @Sendable () -> Void) { leaveRoot = retire }

        func send(_ request: URLRequest, limit: Int) async throws -> (Int, Data, [String: String]) {
            guard let route = request.url.flatMap({ URLComponents(url: $0, resolvingAgainstBaseURL: false) }),
                  route.scheme == "https", route.host == "s3.us-west-004.backblazeb2.com", route.percentEncodedPath == "/" + Self.bucket,
                  request.httpMethod == "GET", request.httpBody == nil,
                  request.value(forHTTPHeaderField: "Authorization")?.contains("Credential=generated-key/") == true
            else { throw reject() }
            if route.percentEncodedQuery == "lifecycle=", limit == 512 << 10 {
                lifecycleReads += 1
                switch lifecycleReads {
                case 1, 4:
                    if lifecycleReads == 4 { await leaveRoot?() }
                    return S3ProviderVersionVerification.xml("""
                        <LifecycleConfiguration>
                        <Rule><ID>Private Rule</ID><Status>Enabled</Status><Filter><Prefix>Private Prefix/</Prefix></Filter><Expiration><Days>30</Days></Expiration></Rule>
                        <Rule><Status>Enabled</Status><Filter><Prefix>Private Prefix/</Prefix></Filter><Expiration><ExpiredObjectDeleteMarker>true</ExpiredObjectDeleteMarker></Expiration></Rule>
                        <Rule><Status>Enabled</Status><NoncurrentVersionExpiration><NoncurrentDays>90</NoncurrentDays></NoncurrentVersionExpiration></Rule>
                        <Rule><Status>Enabled</Status><AbortIncompleteMultipartUpload><DaysAfterInitiation>7</DaysAfterInitiation></AbortIncompleteMultipartUpload></Rule>
                        </LifecycleConfiguration>
                        """)
                case 2: return (404, Data("<Error><Code>NoSuchLifecycleConfiguration</Code></Error>".utf8), [:])
                case 3: return (403, Data(), [:])
                default: throw reject()
                }
            }
            guard let query = route.queryItems, query.contains(.init(name: "list-type", value: "2")),
                  let prefix = query.first(where: { $0.name == "prefix" })?.value, ["", "Nested/"].contains(prefix)
            else { throw reject() }
            if !prefix.isEmpty { childLists += 1 }
            return S3ProviderVersionVerification.xml("""
                <ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Name>\(Self.bucket)</Name>
                <Prefix>\(prefix.isEmpty ? "" : "Nested%2F")</Prefix><Delimiter>%2F</Delimiter><EncodingType>url</EncodingType><IsTruncated>false</IsTruncated>
                \(prefix.isEmpty ? "<CommonPrefixes><Prefix>Nested%2F</Prefix></CommonPrefixes>" : "")</ListBucketResult>
                """)
        }

        private func reject() -> S3Failure {
            refusals += 1
            return .unexpectedReply
        }
    }

    private actor ScalewayWire {
        static let bucket = "generated-scw-versioning"
        static let project = UUID(uuidString: "11111111-2222-4333-8444-555555555555")!
        private(set) var versionReads = 0
        private(set) var projectLists = 0
        private(set) var childLists = 0
        private(set) var refusals = 0

        func send(_ request: URLRequest, limit: Int) throws -> (Int, Data, [String: String]) {
            let credential = "Credential=generated-key@\(Self.project.uuidString.lowercased())/"
            guard let route = request.url.flatMap({ URLComponents(url: $0, resolvingAgainstBaseURL: false) }),
                  route.host == "s3.nl-ams.scw.cloud", route.scheme == "https",
                  request.httpMethod == "GET", request.httpBody == nil,
                  request.value(forHTTPHeaderField: "Authorization")?.contains(credential) == true else { throw reject() }
            let query = route.queryItems ?? []
            if route.percentEncodedPath == "/", query.isEmpty {
                projectLists += 1
                return S3ProviderVersionVerification.xml("""
                    <ListAllMyBucketsResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Buckets>
                    <Bucket><Name>\(Self.bucket)</Name><CreationDate>2026-11-01T00:00:00Z</CreationDate></Bucket>
                    </Buckets></ListAllMyBucketsResult>
                    """)
            }
            guard route.percentEncodedPath == "/" + Self.bucket else { throw reject() }
            if query == [.init(name: "versioning", value: "")] {
                guard limit == 4 << 10 else { throw reject() }
                versionReads += 1
                if versionReads == 2 { return (403, Data(), [:]) }
                guard versionReads == 1 else { throw reject() }
                return S3ProviderVersionVerification.xml("""
                    <VersioningConfiguration xmlns="http://s3.nl-ams.scw.cloud/\(Self.bucket)/doc/2006-03-01/">
                    <Status>Enabled</Status></VersioningConfiguration>
                    """)
            }
            guard let prefix = query.first(where: { $0.name == "prefix" })?.value,
                  prefix.isEmpty || prefix == "Nested/", query.contains(.init(name: "list-type", value: "2"))
            else { throw reject() }
            if !prefix.isEmpty { childLists += 1 }
            let children = prefix.isEmpty ? "<CommonPrefixes><Prefix>Nested%2F</Prefix></CommonPrefixes>" : ""
            return S3ProviderVersionVerification.xml("""
                <ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Name>\(Self.bucket)</Name>
                <Prefix>\(prefix.isEmpty ? "" : "Nested%2F")</Prefix><Delimiter>%2F</Delimiter><EncodingType>url</EncodingType>
                <IsTruncated>false</IsTruncated>\(children)</ListBucketResult>
                """)
        }

        private func reject() -> S3Failure {
            refusals += 1
            return .unexpectedReply
        }
    }

    private nonisolated static func xml(_ text: String) -> (Int, Data, [String: String]) {
        (200, Data(text.utf8), [:])
    }
}
#endif
