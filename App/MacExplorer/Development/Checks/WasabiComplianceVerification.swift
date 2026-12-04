#if DEBUG
import AppKit
@_spi(ApplicationOwnership) @_spi(Qualification) import CloudStorage
@_spi(ApplicationOwnership) import ExplorerCore
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage
@_spi(ApplicationOwnership) @_spi(Qualification) import NetworkStorage

extension OperationAccessRecoveryVerification {
    static func verifyWasabiBucketCompliance(in browser: BrowserViewController) async throws {
        let wire = WasabiComplianceWire()
        let session = S3BucketSession(allowingServerChanges: false, generatedRequest: { try await wire.send($0, limit: $1) })
        let target = try S3BucketTarget(endpoint: "", bucket: "generated-bucket", prefix: "", region: "eu-central-1", service: .wasabi)
        let key = try S3AccessKey(id: "generated-key", secret: "generated-secret", sessionToken: "")
        let page = try await session.connect(to: target, using: key)
        try UIVerification.require(ApplicationS3Bucket.shared.installGenerated(session, page: page, in: browser),
            "Open the generated Wasabi bucket")
        guard let owner = browser.currentS3BucketTab, let folder = page.items.first?.folder else {
            throw UIVerification.Failure(message: "Missing generated Wasabi bucket or child folder")
        }
        let tab = browser.activeID
        var alert: NSAlert?
        owner.metadataAlertForVerification = { alert = $0 }
        defer { owner.metadataAlertForVerification = nil }
        browser.focusBrowserContent()
        browser.renderS3BucketStatus()

        let action = #selector(BrowserViewController.checkWasabiBucketCompliance(_:))
        let menu = BrowserMenus.menu(.go, target: browser)
        guard let item = BrowserMenus.commandItem(action, in: menu) else {
            throw UIVerification.Failure(message: "Missing the Wasabi Compliance command")
        }
        try UIVerification.require(await wire.policyReads == 0 && browser.validateMenuItem(item)
            && browser.statusContextButton.title == "Check Compliance…" && !page.canUpload,
            "Menu discovery and status presentation should require an explicit policy read")
        try UIVerification.require(NSApp.sendAction(action, to: browser, from: item), "Dispatch the native Wasabi Compliance action")
        try await UIVerification.waitUntil("Wasabi Compliance report") { !owner.isLoading && alert != nil }
        let text = alert?.informativeText ?? ""
        try UIVerification.require(await wire.policyReads == 1 && alert?.messageText == "Wasabi Bucket Compliance"
            && alert?.buttons.map(\.title) == ["Done"] && text.contains("reported by Wasabi for “generated-bucket”")
            && text.contains("Policy lock · Locked") && text.contains("Minimum retention · 30 days")
            && text.contains("Conditional hold for new objects · Unreported") && text.contains("Delete after retention · Off")
            && browser.statusContext.stringValue.contains("Wasabi Compliance enabled"),
            "The authored report changed the provider states or offered an edit")
        alert = nil
        try UIVerification.require(NSApp.sendAction(action, to: browser, from: item), "Recheck the same Wasabi bucket")
        try await UIVerification.waitUntil("Wasabi policy not reported") { !owner.isLoading && owner.notice != nil }
        try UIVerification.require(await wire.policyReads == 2 && alert == nil
            && owner.notice == "Wasabi did not report a Compliance policy for this bucket."
            && !browser.statusContext.stringValue.contains("Wasabi Compliance enabled"),
            "A missing policy retained or replaced the earlier report")

        browser.navigate(to: .s3Bucket(folder))
        try await UIVerification.waitUntil("Open the generated Wasabi prefix") { !owner.isLoading && owner.page?.prefix == "Nested/" }
        let nested = BrowserMenus.menu(.go, target: browser)
        try UIVerification.require(BrowserMenus.commandItem(action, in: nested) == nil && !browser.validateMenuItem(item),
            "A nested prefix offered a bucket-wide policy check")
        _ = NSApp.sendAction(action, to: browser, from: item)
        try UIVerification.require(await wire.policyReads == 2 && alert == nil && !owner.isLoading,
            "A stale native menu item sent a bucket-wide request")
        browser.closeTab(id: tab)
        await ApplicationS3Bucket.shared.closeAndDrain()
    }
}

private actor WasabiComplianceWire {
    private(set) var policyReads = 0

    func send(_ request: URLRequest, limit: Int) throws -> (Int, Data, [String: String]) {
        guard let route = request.url.flatMap({ URLComponents(url: $0, resolvingAgainstBaseURL: false) }),
              route.host == "s3.eu-central-1.wasabisys.com", route.scheme == "https", route.percentEncodedPath == "/generated-bucket",
              request.httpMethod == "GET", request.httpBody == nil,
              request.value(forHTTPHeaderField: "Authorization")?.contains("Credential=generated-key/") == true
        else { throw S3Failure.unexpectedReply }
        let query = route.queryItems ?? []
        if query == [.init(name: "compliance", value: "")] {
            guard limit == 4 << 10 else { throw S3Failure.responseLimit }
            policyReads += 1
            if policyReads == 2 { return (404, Data(), [:]) }
            guard policyReads == 1 else { throw S3Failure.unexpectedReply }
            return xml("""
                <BucketComplianceConfiguration xmlns="http://s3.amazonaws.com/doc/2006-03-01/">
                  <Status>enabled</Status><IsLocked>true</IsLocked><LockTime>2026-11-30T12:00:00Z</LockTime>
                  <RetentionDays>30</RetentionDays><DeleteAfterRetention>false</DeleteAfterRetention>
                </BucketComplianceConfiguration>
                """)
        }
        guard let prefix = query.first(where: { $0.name == "prefix" })?.value,
              prefix.isEmpty || prefix == "Nested/", query.contains(.init(name: "list-type", value: "2"))
        else { throw S3Failure.unexpectedReply }
        let children = prefix.isEmpty ? "<CommonPrefixes><Prefix>Nested%2F</Prefix></CommonPrefixes>" : ""
        return xml("""
            <ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Name>generated-bucket</Name>
            <Prefix>\(prefix.isEmpty ? "" : "Nested%2F")</Prefix><Delimiter>%2F</Delimiter><EncodingType>url</EncodingType>
            <IsTruncated>false</IsTruncated>\(children)</ListBucketResult>
            """)
    }

    private func xml(_ text: String) -> (Int, Data, [String: String]) { (200, Data(text.utf8), [:]) }
}
#endif
