#if DEBUG
import AppKit
@_spi(ApplicationOwnership) @_spi(Qualification) import CloudStorage
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage
@_spi(ApplicationOwnership) @_spi(Qualification) import NetworkStorage

@MainActor enum S3EarlierTextPromotionVerification {
    static func run(in browser: BrowserViewController, root: URL) async throws {
        let privateRoot = root.appendingPathComponent("s3-version-activity")
        try await PrivateStateDirectory(directory: privateRoot).prepare()
        let history = S3EarlierTextPromotionHistory(stateDirectory: privateRoot)
        let localTab = browser.activeID
        for mode in Mode.allCases {
            let wire = Wire(mode: mode)
            let session = S3BucketSession(allowingServerChanges: mode != .readOnly,
                allowingAWSVersionPromotion: true, generatedRequest: { try await wire.send($0, limit: $1) })
            let target = try S3BucketTarget(endpoint: "", bucket: Wire.bucket, prefix: "Reviewed", region: "us-east-1",
                expectedBucketOwner: Wire.bucketOwner, service: .amazon)
            let key = try S3AccessKey(id: "generated-key", secret: "generated-secret", sessionToken: "")
            let page = try await session.connect(to: target, using: key, permittingNewObjects: mode != .readOnly,
                permittingAWSVersionPromotion: mode != .readOnly)
            try UIVerification.require(ApplicationS3Bucket.shared.installGenerated(session, page: page, in: browser),
                "Open the generated S3 Version History fixture")
            let tab = browser.activeID
            guard let owner = browser.currentS3BucketTab else {
                throw UIVerification.Failure(message: "S3 Version History fixture has no tab owner")
            }
            owner.earlierVersionHistoryForVerification = history
            owner.listing.selectSourceIndex(0)
            browser.focusBrowserContent()
            var checkedChoice: Bool?
            owner.versionChoiceForVerification = { report, view in
                let buttons = UIVerification.viewTree(from: view).compactMap { $0 as? NSButton }
                let current = buttons.first { $0.title == "Make Earlier Version Current…" }
                let expectPromotion = mode == .checkedPair
                checkedChoice = report.entries.count == 1 && !report.isIncomplete
                    && (current?.isEnabled == true) == expectPromotion
                    && (expectPromotion || current == nil)
                    && buttons.contains { $0.title == "Open Version" && $0.isEnabled }
                    && buttons.contains { $0.title == "Compare to Current" && $0.isEnabled }
                return nil
            }
            let action = #selector(BrowserViewController.showS3VersionHistory(_:))
            let activity = #selector(BrowserViewController.reviewS3EarlierVersionActivity(_:))
            let menu = BrowserMenus.menu(.file, target: browser)
            guard let versions = BrowserMenus.commandItem(action, in: menu),
                  let review = BrowserMenus.commandItem(activity, in: menu) else {
                throw UIVerification.Failure(message: "S3 Version History or its local Activity is missing")
            }
            try UIVerification.require(browser.validateMenuItem(review) && browser.validateMenuItem(versions)
                && NSApp.sendAction(action, to: browser, from: versions), "Open native S3 Version History")
            try await UIVerification.waitUntil("Check the S3 version choices") { !owner.isLoading && checkedChoice != nil }
            let counts = await (wire.versionReads, wire.nonReadRequests)
            try UIVerification.require(checkedChoice == true && counts == (1, 0),
                "Only a checked writable pair with no hidden versions should offer promotion")
            owner.versionChoiceForVerification = nil
            browser.closeTab(id: tab)
            await ApplicationS3Bucket.shared.closeAndDrain()
            try UIVerification.require(browser.activeID == localTab, "Return to the original tab after closing S3")
        }
    }

    private enum Mode: CaseIterable, Sendable { case checkedPair, readOnly, deleteMarker }

    private actor Wire {
        static let bucket = "generated-version-promotion"
        static let bucketOwner = "000000000001"
        let mode: Mode
        private(set) var versionReads = 0
        private(set) var nonReadRequests = 0

        init(mode: Mode) { self.mode = mode }

        func send(_ request: URLRequest, limit: Int) throws -> (Int, Data, [String: String]) {
            guard let method = request.httpMethod, ["GET", "HEAD"].contains(method) else {
                nonReadRequests += 1
                throw S3Failure.unexpectedReply
            }
            guard let url = request.url, let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  parts.host == "s3.us-east-1.amazonaws.com", request.httpBody == nil,
                  request.value(forHTTPHeaderField: "x-amz-expected-bucket-owner") == Self.bucketOwner else {
                throw S3Failure.unexpectedReply
            }
            let parent = "/" + Self.bucket, key = "Reviewed/File.txt", encodedKey = "Reviewed%2FFile.txt"
            let tag = #""current-tag""#
            if method == "HEAD", parts.path == parent + "/" + key, parts.query == nil, limit == 0 {
                return (200, Data(), ["ETag": tag, "Content-Length": "13", "x-amz-version-id": "head-numbered"])
            }
            guard method == "GET", parts.path == parent else { throw S3Failure.unexpectedReply }
            let query = parts.queryItems ?? []
            if query.contains(.init(name: "versions", value: "")) {
                guard query.contains(.init(name: "prefix", value: key)) else { throw S3Failure.unexpectedReply }
                versionReads += 1
                let marker = mode == .deleteMarker ? """
                    <DeleteMarker><Key>\(encodedKey)</Key><VersionId>deleted-numbered</VersionId><IsLatest>false</IsLatest>
                    <LastModified>2026-11-15T10:00:00Z</LastModified></DeleteMarker>
                    """ : ""
                let body = """
                    <ListVersionsResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Name>\(Self.bucket)</Name>
                    <Prefix>\(encodedKey)</Prefix><EncodingType>url</EncodingType><IsTruncated>false</IsTruncated>
                    <Version><Key>\(encodedKey)</Key><VersionId>head-numbered</VersionId><IsLatest>true</IsLatest>
                    <LastModified>2026-11-24T10:00:00Z</LastModified><ETag>\(tag)</ETag><Size>13</Size><StorageClass>STANDARD</StorageClass></Version>
                    <Version><Key>\(encodedKey)</Key><VersionId>earlier-numbered</VersionId><IsLatest>false</IsLatest>
                    <LastModified>2026-11-18T10:00:00Z</LastModified><ETag>"earlier-tag"</ETag><Size>11</Size><StorageClass>STANDARD</StorageClass></Version>
                    \(marker)</ListVersionsResult>
                    """
                return (200, Data(body.utf8), [:])
            }
            guard query.contains(.init(name: "prefix", value: "Reviewed/")) else { throw S3Failure.unexpectedReply }
            let listing = """
                <ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Name>\(Self.bucket)</Name>
                <Prefix>Reviewed%2F</Prefix><Delimiter>%2F</Delimiter><EncodingType>url</EncodingType><IsTruncated>false</IsTruncated>
                <Contents><Key>\(encodedKey)</Key><ETag>\(tag)</ETag><Size>13</Size><StorageClass>STANDARD</StorageClass></Contents></ListBucketResult>
                """
            return (200, Data(listing.utf8), [:])
        }
    }
}
#endif
