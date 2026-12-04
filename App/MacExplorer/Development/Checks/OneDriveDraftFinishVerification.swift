#if DEBUG
import AppKit
@_spi(ApplicationOwnership) @_spi(Qualification) import CloudStorage
import CryptoKit
import FileOperations
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage
@_spi(ApplicationOwnership) @_spi(Qualification) import NetworkStorage

@MainActor enum OneDriveDraftFinishVerification {
    static func run(in browser: BrowserViewController, root: URL) async throws {
        let wire = Wire()
        func connect() async throws -> (OneDriveSession, OneDrivePage) {
            let session = OneDriveSession(generatedRequest: { request, limit in try await wire.send(request, limit: limit) })
            let grant = try OneDriveConsent.generated(allowingChanges: true)
            let page = try await session.connect(grant.consent, callback: grant.callback)
            return (session, page)
        }

        let history = OneDrivePublicationHistory(stateDirectory: root)
        let (warm, first) = try await connect()
        guard let selected = first.items.first, first.canReplaceTextDraft(selected) else {
            throw UIVerification.Failure(message: "Missing the generated OneDrive revision")
        }
        let edited = try TextDocumentValue.original(Wire.edited)
        let reply = try await warm.replaceTextWithDraft(edited, original: selected, temporaryName: Wire.copyName,
            in: first, history: history) { true }
        let (warmWrites, warmTickets) = await (wire.submissions, wire.finalTickets)
        try UIVerification.require(reply == .needsReview && warmWrites == [.copy, .recycle] && warmTickets == 0,
            "The fixture did not stop before preparing the final upload")
        await warm.disconnect()

        let (cold, reopened) = try await connect()
        try UIVerification.require(ApplicationOneDrive.shared.installGenerated(cold, page: reopened, in: browser),
            "Open the same generated OneDrive account and folder")
        guard let owner = browser.currentOneDriveTab, let window = browser.viewIfLoaded?.window else {
            throw UIVerification.Failure(message: "Missing the generated OneDrive activity window")
        }
        let tab = browser.activeID
        defer { browser.closeTab(id: tab) }
        let priorEngine = browser.recoverableFileOperations
        browser.recoverableFileOperations = RecoverableFileOperations(
            journalDirectory: root.appendingPathComponent("edited-copy-history", isDirectory: true),
            activity: ApplicationFileActivity.beginOperation, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        defer { browser.recoverableFileOperations = priorEngine }
        owner.publicationHistoryForVerification = history
        let recovered = root.appendingPathComponent("Recovered OneDrive Edit.txt")
        owner.downloadDestinationForVerification = { recovered }
        browser.focusBrowserContent()

        func button(_ title: String) -> NSButton? {
            guard let view = window.attachedSheet?.contentView else { return nil }
            return UIVerification.viewTree(from: view).compactMap { $0 as? NSButton }.first { $0.title == title }
        }

        func review(choosing title: String) async throws {
            try UIVerification.require(owner.canReviewActivity, "The connected folder could not open its activity")
            owner.reviewActivity()
            try await UIVerification.waitUntil("Show the retained OneDrive activity") { button("Check Name") != nil }
            button("Check Name")?.performClick(nil)
            try await UIVerification.waitUntil("Offer Finish Publishing after checking the copy") { button("Finish Publishing") != nil }
            button(title)?.performClick(nil)
            try await UIVerification.waitUntil("Settle the selected OneDrive activity action") { !owner.isLoading }
        }

        try await review(choosing: "Done")
        let dismissedWrites = await wire.submissions
        try UIVerification.require(dismissedWrites == [.copy, .recycle], "Dismissing the offer sent a request")
        try await review(choosing: "Save Edited Copy Locally…")
        try UIVerification.require(owner.notice?.contains("Saved the checked edited copy on this Mac") == true,
            "The generated OneDrive download stopped: \(owner.notice ?? "no result")")
        let saved = try await Task.detached {
            let file = try FileHandle(forReadingFrom: recovered)
            defer { try? file.close() }
            return try file.read(upToCount: Wire.edited.count + 1)
        }.value
        let downloadedWrites = await wire.submissions
        try UIVerification.require(saved == Wire.edited && downloadedWrites == [.copy, .recycle]
            && owner.notice?.contains("Saved the checked edited copy on this Mac") == true,
            "Saving the exact edited sibling locally did not preserve provider state")
        let pendingAfterDownload = try await cold.pendingPublications(in: reopened, history: history)
        try UIVerification.require(pendingAfterDownload.count == 1, "A local download retired the pending replacement")
        try await review(choosing: "Finish Publishing")
        let (finalWrites, finalTickets) = await (wire.submissions, wire.finalTickets)
        try UIVerification.require(owner.notice?.contains("Published the checked OneDrive copy") == true
            && owner.page?.items.map(\.name).sorted() == [Wire.copyName, Wire.originalName]
            && finalWrites == [.copy, .recycle, .final] && finalTickets == 1,
            "Finish did not keep the sibling or sent another provider retirement")
        guard let current = owner.page else { throw OneDriveFailure.changed }
        let pending = try await cold.pendingPublications(in: current, history: history)
        try UIVerification.require(pending.isEmpty, "The verified publication left an active receipt")
        browser.closeTab(id: tab)
        await ApplicationOneDrive.shared.closeAndDrain()
    }

    private actor Wire {
        enum Submission: Equatable, Sendable { case copy, recycle, final }
        static let originalName = "Notes.txt"
        static let copyName = "Notes Edited Copy.txt"
        static let edited = Data("Generated OneDrive edit.\n".utf8)
        private static let original = Data("Original OneDrive text.\n".utf8)
        private static let drive = "A1100FF6690"
        private static let rootID = drive + "!100"
        private static let fileID = drive + "!101"
        private static let copyID = drive + "!102"
        private static let finalID = drive + "!103"
        private static let token = "generated-onedrive-finish"
        private static let route = "/v1.0/drives/" + drive
        private static let rootRoute = route + "/root"
        private static let rootItemRoute = route + "/items/" + rootID
        private static let uploadHost = "generated.up.1drv.com"
        private static let contentHost = "generated.files.1drv.com"
        private(set) var submissions: [Submission] = []
        private(set) var finalTickets = 0
        private var checkedDeletedItem = false

        func send(_ request: URLRequest, limit: Int) throws -> (Int, Data, [String: String]) {
            guard let url = request.url, url.scheme == "https" else { throw OneDriveFailure.changed }
            let method = request.httpMethod ?? "GET", path = url.path
            if url.host == "login.microsoftonline.com", method == "POST", path == "/consumers/oauth2/v2.0/token" {
                return json(#"{"token_type":"Bearer","scope":"Files.ReadWrite","expires_in":900,"access_token":"\#(Self.token)"}"#)
            }
            if url.host == Self.contentHost || url.host == Self.uploadHost {
                guard request.value(forHTTPHeaderField: "Authorization") == nil,
                      request.value(forHTTPHeaderField: "Cookie") == nil else { throw OneDriveFailure.changed }
                if url.host == Self.uploadHost {
                    return try upload(method: method, path: path, request: request)
                }
                guard method == "GET", request.value(forHTTPHeaderField: "Accept-Encoding") == "identity",
                      let object = item(path.split(separator: "/").last.map(String.init) ?? ""), object.bytes.count <= limit
                else { throw OneDriveFailure.changed }
                return (200, object.bytes, [:])
            }
            guard url.host == "graph.microsoft.com",
                  request.value(forHTTPHeaderField: "Authorization") == "Bearer " + Self.token else { throw OneDriveFailure.changed }
            let fileRoute = Self.route + "/items/" + Self.fileID
            if method == "DELETE", path == fileRoute {
                guard submissions == [.copy], request.value(forHTTPHeaderField: "If-Match") == #""item-101""#,
                      request.httpBody == nil else { throw OneDriveFailure.changed }
                submissions.append(.recycle)
                return (204, Data(), [:])
            }
            if method == "POST", path.hasPrefix(Self.rootItemRoute + ":/"), path.hasSuffix(":/createUploadSession") {
                return try ticket(path: path, request: request)
            }
            guard method == "GET", request.httpBody == nil else { throw OneDriveFailure.changed }
            let root = #"{"id":"\#(Self.rootID)","name":"root","folder":{},"root":{}}"#
            if path == "/v1.0/me/drives" {
                return json(#"{"value":[{"id":"\#(Self.drive)","driveType":"personal","owner":{"user":{"displayName":"Generated"}}}]}"#)
            }
            if path == Self.route { return json(#"{"id":"\#(Self.drive)","driveType":"personal"}"#) }
            if path == Self.rootRoute || path == Self.rootItemRoute { return json(root) }
            if path == Self.rootItemRoute + "/children" {
                let visible = [Self.fileID, Self.copyID, Self.finalID].compactMap { item($0)?.row }
                return json("{\"value\":[\(visible.joined(separator: ","))]}")
            }
            if path.hasPrefix(Self.rootRoute + ":/") {
                let name = String(path.dropFirst(Self.rootRoute.count + 2))
                let items = [Self.fileID, Self.copyID, Self.finalID].compactMap(item)
                if let found = items.first(where: { $0.name == name }) { return json(found.row) }
                return (404, Data(), [:])
            }
            if path.hasPrefix(Self.route + "/items/") {
                let suffix = path.dropFirst((Self.route + "/items/").count)
                let id = suffix.split(separator: "/").first.map(String.init) ?? ""
                let includeDeleted = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                    .contains(.init(name: "includeDeletedItems", value: "true")) == true
                if includeDeleted, id == Self.fileID, submissions.contains(.recycle) {
                    let deleted = checkedDeletedItem ? #","deleted":{}"# : ""
                    checkedDeletedItem = true
                    return json(#"{"id":"\#(Self.fileID)","name":"\#(Self.originalName)"\#(deleted),"parentReference":{"id":"\#(Self.rootID)","driveId":"\#(Self.drive)","driveType":"personal"}}"#)
                }
                guard let object = item(id) else { return (404, Data(), [:]) }
                if suffix.hasSuffix("/content") {
                    let address = "https://\(Self.contentHost)/content/\(id)?proof=generated"
                    return (302, Data(), ["Location": address])
                }
                return json(object.row)
            }
            throw OneDriveFailure.changed
        }

        private func ticket(path: String, request: URLRequest) throws -> (Int, Data, [String: String]) {
            let name = path.dropFirst(Self.rootItemRoute.count + 2).dropLast(":/createUploadSession".count)
            guard let data = request.httpBody, let metadata = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let body = metadata["item"] as? [String: Any], body["name"] as? String == String(name),
                  body["fileSize"] as? Int == Self.edited.count, body["@microsoft.graph.conflictBehavior"] as? String == "fail"
            else { throw OneDriveFailure.changed }
            let suffix: String
            if name == Self.copyName, submissions.isEmpty { suffix = "copy" }
            else if name == Self.originalName, submissions == [.copy, .recycle] {
                finalTickets += 1
                suffix = "final"
            } else { throw OneDriveFailure.changed }
            let address = "https://\(Self.uploadHost)/up/\(suffix)?proof=generated"
            let expiry = Date().addingTimeInterval(600).formatted(.iso8601)
            return json(#"{"uploadUrl":"\#(address)","expirationDateTime":"\#(expiry)","nextExpectedRanges":["0-"]}"#)
        }

        private func upload(method: String, path: String, request: URLRequest) throws -> (Int, Data, [String: String]) {
            guard method == "PUT", request.httpBody == Self.edited,
                  request.value(forHTTPHeaderField: "Content-Range") == "bytes 0-\(Self.edited.count - 1)/\(Self.edited.count)"
            else { throw OneDriveFailure.changed }
            let id: String
            if path == "/up/copy", submissions.isEmpty {
                submissions.append(.copy)
                id = Self.copyID
            } else if path == "/up/final", finalTickets == 1, submissions == [.copy, .recycle] {
                submissions.append(.final)
                id = Self.finalID
            } else { throw OneDriveFailure.changed }
            guard let object = item(id) else { throw OneDriveFailure.changed }
            return (201, Data(object.row.utf8), [:])
        }

        private func item(_ id: String) -> (name: String, bytes: Data, row: String)? {
            let name: String, bytes: Data
            switch id {
            case Self.fileID where !submissions.contains(.recycle): (name, bytes) = (Self.originalName, Self.original)
            case Self.copyID where submissions.contains(.copy): (name, bytes) = (Self.copyName, Self.edited)
            case Self.finalID where submissions.contains(.final): (name, bytes) = (Self.originalName, Self.edited)
            default: return nil
            }
            let sha1 = Insecure.SHA1.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            let suffix = id.suffix(3)
            let row = #"{"id":"\#(id)","name":"\#(name)","size":\#(bytes.count),"eTag":"\"item-\#(suffix)\"","cTag":"content-\#(suffix)","file":{"hashes":{"sha1Hash":"\#(sha1)"}},"parentReference":{"id":"\#(Self.rootID)","driveId":"\#(Self.drive)"}}"#
            return (name, bytes, row)
        }

        private func json(_ value: String) -> (Int, Data, [String: String]) { (200, Data(value.utf8), [:]) }
    }
}
#endif
