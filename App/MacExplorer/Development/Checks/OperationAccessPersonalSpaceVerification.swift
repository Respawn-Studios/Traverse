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
    enum StreamedPersonalDownload: Equatable { case file, folder, version, projectFolder }

    enum SpaceNameSearch: Sendable { case personal, project }

    static func verifyPersonalSpace(_ provider: WebDAVProvider, in browser: BrowserViewController, root: URL,
                                            streamed: StreamedPersonalDownload? = nil, onlyTrash: Bool = false,
                                            onlyCreation: Bool = false, onlyFolderTab: Bool = false,
                                            onlyProjectFolderTab: Bool = false, onlyNestedCreation: Bool = false,
                                            onlyLinks: Bool = false, onlyProjectLinks: Bool = false, onlySearch: SpaceNameSearch? = nil,
                                            onlyIncomingShares: Bool = false) async throws {
        let streaming = streamed == .file, streamingFolder = streamed == .folder, streamingVersion = streamed == .version
        let streamingProject = streamed == .projectFolder
        let projectSearch = onlySearch == .project
        let listsProjectFolder = streamingProject || onlyProjectFolderTab || onlyProjectLinks || projectSearch
        let createsFolder = onlyCreation || onlyNestedCreation
        let command = provider == .openCloud ? #selector(BrowserViewController.connectOpenCloud(_:))
            : #selector(BrowserViewController.connectOwnCloudInfiniteScale(_:))
        if !onlyIncomingShares {
            let controls = try await ApplicationWebDAV.shared.verifyConnectionSurface(provider, settings: browser.settings,
                capture: root.appendingPathComponent("personal-space-sign-in.png"))
            try require(controls && CloudConnectionChooser.newConnectionRoutes(in: browser).contains(.webDAV(provider)) && browser.commandEnabled(command),
                "The Personal space provider lacked its native sign-in choices")
        }

        let userID = "1584716d-8409-4dd8-9abf-d9b27e73f546", host = "owncloud.example.test"
        let service = "https://\(host)"
        let prefix = provider == .openCloud ? "" : "/office"
        let driveID = "storage-users-1$" + userID
        let space = prefix + "/dav/spaces/" + driveID + "/"
        let trash = prefix + "/dav/spaces/trash-bin/" + driveID + "/"
        let folder = space + "Reports/"
        let creationParent = onlyNestedCreation ? folder : space
        let newFolderName = "Created Folder", creations = GeneratedWebDAVFolderCreates()
        let newFolderPath = creationParent + newFolderName
        let pendingFolderName = "Pending Folder"
        let pendingFolderPath = creationParent + pendingFolderName
        let projectNode = "93540dd3-7bf9-4174-b622-fe8c68cd1bfb"
        let projectID = "storage-users-1$" + projectNode
        let projectSpace = prefix + "/dav/spaces/" + projectID + "/"
        let projectFile = projectSpace + "Project.txt"
        let projectFolder = projectSpace + "Reports/"
        let projectMember = projectFolder + "Project.txt"
        let projectContents = streamingProject ? Data(repeating: 0x31, count: (17 << 20) + 11)
            : Data("Generated from a checked Project Space.\n".utf8)
        let projectLookups = GeneratedProviderBodyReads()
        let folderID = "82159ab4-9b1c-4bbb-a6e1-6905bdb8a9df"
        let note = streaming || streamingFolder ? Data(repeating: 0x2e, count: (17 << 20) + 127)
            : Data("Generated from an ownCloud Personal space.\n".utf8)
        let notePath = folder + "Notes.txt"
        let noteID = "c687e476-676b-4c07-8656-0abd7e00769a"
        let permissionsRoot = prefix + "/graph/v1beta1/drives/" + driveID
        let permissionsReads = GeneratedProviderBodyReads()
        let reportCatalogs = GeneratedProviderBodyReads(), shareMounts = GeneratedProviderBodyReads()
        let shareOwner = "9201e2e1-7a61-4121-9c45-c72d47f215a2"
        let incomingID = "storage-users-1$" + shareOwner + "!" + noteID
        let incomingMount = "/dav/spaces/" + incomingID
        let incomingName = "Generated Shared Report.txt"
        let searchRoot = projectSearch ? projectSpace : space
        let searchPath = projectSearch ? projectMember : notePath
        let searchDrive = projectSearch ? projectID : driveID
        let searchTerm = projectSearch ? "Project" : "Notes"
        let searchBytes = projectSearch ? projectContents.count : note.count
        let meta = prefix + "/dav/meta/" + driveID + "!" + noteID
        let revision = meta + "/v/" + noteID + ".REV.2024-08-30T10:00:00Z"
        let prior = streamingVersion ? Data(repeating: 0x76, count: (17 << 20) + 67)
            : Data("Earlier generated Personal space note.\n".utf8)
        let historicalReads = GeneratedProviderBodyReads()
        let folderReads = GeneratedProviderBodyReads()
        let searchReports = GeneratedProviderBodyReads()
        let folderReadRelease = GeneratedUploadRelease()
        let rootReplacement = GeneratedComparisonFence()
        let tokenBinding = "Basic " + Data("generated-user:generated-token".utf8).base64EncodedString()
        let browserBinding = "Bearer generated-opencloud-session"
        let session = WebDAVSession(serverChanges: createsFolder || onlyFolderTab ? .previewCheckedChanges : .readOnly,
            generatedRequest: { request, statuses, limit in
            guard let url = request.url, url.host == host else { throw WebDAVFailure.accessDenied }
            if provider == .openCloud, request.value(forHTTPHeaderField: "Authorization") == nil {
                switch (request.httpMethod, url.path) {
                case ("GET", "/.well-known/webfinger"):
                    let discovery = """
                        {"subject":"\(service)","links":[{"rel":"http://openid.net/specs/connect/1.0/issuer","href":"\(service)"}],
                         "properties":{"http://opencloud.eu/ns/oidc/client_id":"TraverseDesktop",
                         "http://opencloud.eu/ns/oidc/scopes":["openid"]}}
                        """
                    return (200, Data(discovery.utf8), nil, nil)
                case ("GET", "/.well-known/openid-configuration"):
                    let metadata = """
                        {"issuer":"\(service)","authorization_endpoint":"\(service)/authorize","token_endpoint":"\(service)/token",
                         "response_types_supported":["code"],"code_challenge_methods_supported":["S256"]}
                        """
                    return (200, Data(metadata.utf8), nil, nil)
                case ("POST", "/token"):
                    guard let body = request.httpBody.flatMap({ String(data: $0, encoding: .utf8) }),
                          body.contains("code=generated-opencloud-code"), body.contains("code_verifier="),
                          !body.contains("client_secret") else { throw WebDAVFailure.signInRequired }
                    return (200, Data(#"{"access_token":"generated-opencloud-session","token_type":"Bearer","expires_in":300}"#.utf8),
                        nil, nil)
                default: throw WebDAVFailure.signInRequired
                }
            }
            let authorization = request.value(forHTTPHeaderField: "Authorization")
            let sharingQuery = onlyLinks && provider == .openCloud && request.httpMethod == "GET"
                && url.path.hasPrefix(permissionsRoot + "/") && url.path.hasSuffix("/permissions")
            guard url.query == nil || sharingQuery, authorization == (provider == .openCloud ? browserBinding : tokenBinding)
                    || createsFolder && authorization == tokenBinding else { throw WebDAVFailure.accessDenied }
            switch (request.httpMethod, url.path) {
            case ("GET", prefix + "/graph/v1.0/me"):
                return (200, Data(#"{"id":"\#(userID)"}"#.utf8), nil, nil)
            case ("GET", prefix + "/graph/v1.0/me/drive"):
                let reply = #"{"id":"\#(driveID)","driveType":"personal","owner":{"user":{"id":"\#(userID)"}},"root":{"id":"\#(driveID)","webDavUrl":"https://\#(host)\#(space)"}}"#
                return (200, Data(reply.utf8), nil, nil)
            case ("GET", prefix + "/graph/v1.0/me/drives"):
                let reply = #"{"value":[{"id":"\#(projectID)","name":"Generated Project Space","driveType":"project","root":{"id":"\#(projectID)","webDavUrl":"\#(service)\#(projectSpace)"}}]}"#
                return (200, Data(reply.utf8), nil, nil)
            case ("GET", "/graph/v1beta1/me/drive/sharedWithMe") where onlyIncomingShares:
                guard statuses == [200], limit == 512 << 10, request.httpBody == nil else { throw Failure.invalid }
                await reportCatalogs.record()
                let identity = #"{"user":{"id":"\#(shareOwner)","@libre.graph.userType":"Member"}}"#
                return (200, Data("""
                    {"value":[{"id":"generated-wrapper","name":"\(incomingName)","@UI.Hidden":false,
                    "eTag":"\\"shared\\"","file":{},"createdBy":\(identity),"remoteItem":{"id":"\(incomingID)",
                    "name":"\(incomingName)","eTag":"\\"shared\\"","file":{},"size":12,
                    "parentReference":{"driveId":"storage-users-1$\(shareOwner)","driveType":"personal"},
                    "permissions":[{"id":"generated-permission","roles":["b1e2218d-eef8-4d4c-b82d-0f1a1b48f3b5"],
                    "grantedToV2":{"user":{"id":"\(userID)"}},"invitation":{"invitedBy":\(identity)}}]}}]}
                    """.utf8), nil, nil)
            case ("PROPFIND", incomingMount) where onlyIncomingShares:
                guard request.value(forHTTPHeaderField: "Depth") == "0", statuses == [207], limit == 16 << 10,
                      request.httpBody.flatMap({ String(data: $0, encoding: .utf8) })?.contains("<oc:privatelink/>") == true
                else { throw Failure.invalid }
                await shareMounts.record()
                return (207, Data("""
                    <d:multistatus xmlns:d="DAV:" xmlns:o="http://owncloud.org/ns">
                    <d:response><d:href>\(incomingMount)</d:href><d:propstat><d:prop><d:resourcetype/>
                    <o:fileid>\(incomingID)</o:fileid><o:id>\(incomingID)</o:id><o:permissions>S</o:permissions>
                    <d:getetag>"shared"</d:getetag><d:getcontentlength>12</d:getcontentlength>
                    <o:privatelink>\(service)/f/\(incomingID)</o:privatelink>
                    </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>
                    """.utf8), nil, nil)
            case ("REPORT", let path) where onlySearch != nil && [searchRoot, String(searchRoot.dropLast())].contains(path):
                let body = request.httpBody.flatMap { String(data: $0, encoding: .utf8) }
                guard request.value(forHTTPHeaderField: "Depth") == "infinity", statuses == [207], limit == 1 << 20,
                      body?.contains("<oc:pattern>name:&quot;*\(searchTerm)*&quot;</oc:pattern>") == true else { throw Failure.invalid }
                await searchReports.record()
                let report = """
                    <d:multistatus xmlns:d="DAV:" xmlns:o="http://owncloud.org/ns">
                    <d:response><d:href>\(searchPath)</d:href><d:propstat><d:prop><d:resourcetype/>
                    <o:fileid>\(searchDrive)!\(noteID)</o:fileid><o:name>\(searchTerm).txt</o:name><d:getcontentlength>\(searchBytes)</d:getcontentlength>
                    </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>
                    """
                return (207, Data(report.utf8), nil, nil)
            case ("MKCOL", let path) where createsFolder && (path == newFolderPath || onlyNestedCreation && path == pendingFolderPath):
                let pending = path == pendingFolderPath
                await creations.reached("MKCOL")
                guard authorization == tokenBinding, request.httpBody == nil, request.value(forHTTPHeaderField: "If-None-Match") == "*",
                      statuses.isEmpty, limit == 0, await creations.record(pending ? pendingFolderName : newFolderName) else {
                    throw WebDAVFailure.unexpectedReply
                }
                return (pending ? 503 : 201, Data(), nil, nil)
            case ("PROPFIND", let path) where onlyTrash && [trash, String(trash.dropLast())].contains(path):
                guard request.value(forHTTPHeaderField: "Depth") == "1" else { throw WebDAVFailure.unexpectedReply }
                let reply = """
                    <d:multistatus xmlns:d="DAV:" xmlns:o="http://owncloud.org/ns">
                    <d:response><d:href>\(trash)</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype>
                    </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
                    <d:response><d:href>\(trash)75cb0ca5-f0cc-47b1-a8ba-b428b4da03a4</d:href><d:propstat><d:prop>
                    <d:resourcetype/><d:getcontentlength>12</d:getcontentlength>
                    <o:trashbin-original-filename>Deleted Note.txt</o:trashbin-original-filename>
                    <o:trashbin-original-location>Reports/Deleted Note.txt</o:trashbin-original-location>
                    <o:trashbin-delete-datetime>Fri, 27 Nov 2026 01:42:10 +0000</o:trashbin-delete-datetime>
                    </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
                    </d:multistatus>
                    """
                return (207, Data(reply.utf8), nil, nil)
            case ("PROPFIND", let path) where [projectSpace, String(projectSpace.dropLast()), projectFile,
                projectFolder, String(projectFolder.dropLast()), projectMember].contains(path):
                let asksForLink = request.httpBody.flatMap { String(data: $0, encoding: .utf8) }?.contains("<oc:privatelink/>") == true
                func link(_ node: String) -> String {
                    asksForLink ? "<o:privatelink>\(service)\(prefix)/f/\(projectID)!\(node)</o:privatelink>" : ""
                }
                func collection(_ href: String, node: String) -> String {
                    """
                    <d:response><d:href>\(href)</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype>
                    <o:fileid>\(projectID)!\(node)</o:fileid><o:id>\(projectID)!\(node)</o:id><o:permissions>R</o:permissions>\(link(node))</d:prop>
                    <d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
                    """
                }
                let observedNode = await rootReplacement.armed ? userID : projectNode
                let root = collection(projectSpace, node: observedNode)
                let folder = collection(projectFolder, node: folderID)
                let selectedFile = listsProjectFolder ? projectMember : projectFile
                let file = """
                    <d:response><d:href>\(selectedFile)</d:href><d:propstat><d:prop><d:resourcetype/>
                    <d:getetag>"project"</d:getetag><d:getcontentlength>\(projectContents.count)</d:getcontentlength>
                    <o:fileid>\(projectID)!\(noteID)</o:fileid><o:id>\(projectID)!\(noteID)</o:id><o:permissions>R</o:permissions>\(link(noteID))</d:prop>
                    <d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
                    """
                let depth = request.value(forHTTPHeaderField: "Depth")
                let rows: String
                let spelled = path.hasSuffix("/") ? path : path + "/"
                if spelled == projectSpace, depth == "1" {
                    await projectLookups.record()
                    rows = root + (listsProjectFolder ? folder : file)
                } else if spelled == projectSpace, depth == "0" { rows = root }
                else if spelled == projectFolder, depth == "1" { rows = folder + file }
                else if spelled == projectFolder, depth == "0" { rows = folder }
                else if path == selectedFile, depth == "0" { rows = file }
                else { throw WebDAVFailure.unexpectedReply }
                return (207, Data(("<d:multistatus xmlns:d=\"DAV:\" xmlns:o=\"http://owncloud.org/ns\">" + rows + "</d:multistatus>").utf8), nil, nil)
            case ("GET", projectFile), ("GET", projectMember):
                guard request.value(forHTTPHeaderField: "If-Match") == "\"project\"" else { throw WebDAVFailure.changed }
                if onlyProjectFolderTab || onlyProjectLinks || projectSearch { await folderReads.record() }
                if streamingProject {
                    guard url.path == projectMember, request.value(forHTTPHeaderField: "Accept-Encoding") == "identity",
                          statuses == [200], limit == projectContents.count else { throw Failure.invalid }
                    await folderReads.record()
                    try await folderReadRelease.waitForRelease()
                }
                return (200, projectContents, "\"project\"", nil)
            case ("PROPFIND", let path) where [meta + "/v", meta + "/v/"].contains(path):
                guard request.value(forHTTPHeaderField: "Depth") == "1" else { throw WebDAVFailure.changed }
                let history = """
                    <d:multistatus xmlns:d="DAV:">
                    <d:response><d:href>\(meta)</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype>
                    </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
                    <d:response><d:href>\(revision)</d:href><d:propstat><d:prop><d:resourcetype/>
                    <d:getetag>"prior"</d:getetag><d:getcontentlength>\(prior.count)</d:getcontentlength>
                    <d:getlastmodified>Fri, 30 Aug 2024 10:00:00 GMT</d:getlastmodified>
                    </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
                    </d:multistatus>
                    """
                return (207, Data(history.utf8), nil, nil)
            case ("PROPFIND", let path):
                let asksForLink = request.httpBody.flatMap { String(data: $0, encoding: .utf8) }?.contains("<oc:privatelink/>") == true
                func row(_ href: String, folder: Bool, suffix: String) -> String {
                    let type = folder ? "<d:resourcetype><d:collection/></d:resourcetype>" : "<d:resourcetype/>"
                    let props = folder ? "<o:permissions>RDNVCKZP</o:permissions>" :
                        "<d:getcontentlength>\(note.count)</d:getcontentlength><d:getetag>\"checked\"</d:getetag><o:favorite>0</o:favorite><o:permissions>R</o:permissions>"
                    let link = asksForLink ? "<o:privatelink>\(service)\(prefix)/f/\(driveID)\(suffix)</o:privatelink>" : ""
                    return """
                    <d:response><d:href>\(href)</d:href><d:propstat><d:prop>\(type)\(props)\(link)
                    <o:fileid>\(driveID)\(suffix)</o:fileid><o:id>\(driveID)\(suffix)</o:id></d:prop>
                    <d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
                    """
                }
                let depth = request.value(forHTTPHeaderField: "Depth")
                let correctlySpelled = path.hasSuffix("/") ? path : path + "/"
                let observedRoot = await rootReplacement.armed ? projectNode : userID
                let rootFolder = row(space, folder: true, suffix: "!" + observedRoot)
                let reportFolder = row(folder, folder: true, suffix: "!" + folderID)
                let item = row(notePath, folder: false, suffix: "!" + noteID)
                let didCreate = createsFolder ? await creations.contains(newFolderName) : false
                let created = row(creationParent + "Created%20Folder/", folder: true, suffix: "!" + projectNode)
                let rows: String
                if onlyNestedCreation, correctlySpelled == pendingFolderPath + "/" {
                    guard depth == "0" else { throw WebDAVFailure.unexpectedReply }
                    guard await creations.contains(pendingFolderName) else { return (404, Data(), nil, nil) }
                    await creations.reached("checked pending name")
                    rows = row(creationParent + "Pending%20Folder/", folder: true,
                        suffix: "!a4bd363d-ec74-43de-9038-b11bdbb0f029")
                } else if createsFolder, correctlySpelled == newFolderPath + "/" {
                    guard depth == "0" || depth == "1" else { throw WebDAVFailure.unexpectedReply }
                    await creations.reached(didCreate ? "created folder" : "vacant name")
                    guard didCreate else { return (404, Data(), nil, nil) }
                    rows = created
                }
                else if depth == "1", correctlySpelled == space {
                    rows = rootFolder + reportFolder + (didCreate && !onlyNestedCreation ? created : "")
                }
                else if depth == "0", correctlySpelled == space { rows = rootFolder }
                else if depth == "1", correctlySpelled == folder {
                    rows = reportFolder + item + (didCreate && onlyNestedCreation ? created : "")
                }
                else if depth == "0", streamed != nil || onlyFolderTab || onlyNestedCreation || onlyLinks || onlySearch != nil,
                        correctlySpelled == folder { rows = reportFolder }
                else if depth == "0", path == notePath { rows = item }
                else { throw WebDAVFailure.unexpectedReply }
                return (207, Data(("<d:multistatus xmlns:d=\"DAV:\" xmlns:o=\"http://owncloud.org/ns\">" + rows + "</d:multistatus>").utf8),
                    nil, nil)
            case ("GET", let path) where onlyLinks && provider == .openCloud && path.hasPrefix(permissionsRoot + "/"):
                let counts = [
                    permissionsRoot + "/root/permissions": 0,
                    permissionsRoot + "/items/" + driveID + "!" + folderID + "/permissions": 1,
                    permissionsRoot + "/items/" + driveID + "!" + noteID + "/permissions": 2,
                ]
                guard URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems == [.init(name: "$count", value: "true")],
                      statuses == [200], limit == 128 << 10, request.httpBody == nil,
                      let count = counts[path] else { throw WebDAVFailure.unexpectedReply }
                await permissionsReads.record()
                if count == 2 { return (403, Data(), nil, nil) }
                let value = count == 0 ? "" : #","value":[{"id":"generated-grant","link":{"type":"view","webUrl":"https://example.test/private"}}]"#
                let body = #"{"@libre.graph.permissions.actions.allowedValues":["libre.graph/driveItem/permissions/read"],"@odata.count":\#(count)\#(value)}"#
                return (200, Data(body.utf8), nil, nil)
            case ("GET", notePath):
                guard request.value(forHTTPHeaderField: "If-Match") == "\"checked\"" else { throw WebDAVFailure.changed }
                await folderReads.record()
                if streaming || streamingFolder {
                    guard request.value(forHTTPHeaderField: "Accept-Encoding") == "identity" else { throw Failure.invalid }
                }
                if !streaming { try await folderReadRelease.waitForRelease() }
                return (200, note, "\"checked\"", nil)
            case ("GET", revision):
                guard request.value(forHTTPHeaderField: "If-Match") == "\"prior\"",
                      request.value(forHTTPHeaderField: "Accept-Encoding") == "identity" else { throw WebDAVFailure.changed }
                await historicalReads.record()
                return (200, prior, "\"prior\"", nil)
            default: throw WebDAVFailure.unexpectedReply
            }
        })
        let server = try WebDAVServer(address: service + prefix)
        let page: WebDAVFolderPage
        if provider == .openCloud {
            let browserPage = try await session.connectOpenCloud(to: server, confirmingIdentityProvider: { _ in false }, openingApproval: { authorization in
                guard authorization.host == host,
                      let items = URLComponents(url: authorization, resolvingAgainstBaseURL: false)?.queryItems,
                      let state = items.first(where: { $0.name == "state" })?.value,
                      let target = items.first(where: { $0.name == "redirect_uri" })?.value,
                      var callback = URLComponents(string: target), callback.path == "/traverse/opencloud" else { return false }
                callback.queryItems = [.init(name: "state", value: state), .init(name: "code", value: "generated-opencloud-code")]
                guard let address = callback.url else { return false }
                Task { _ = try? await URLSession.shared.data(from: address) }
                return true
            })
            if createsFolder {
                try require(!browserPage.canCreateFolder, "OpenCloud browser approval granted a token-only write")
                await session.disconnect()
                page = try await session.connectPersonalSpace(on: server, provider: provider,
                    username: "generated-user", appToken: "generated-token")
            } else { page = browserPage }
        } else {
            page = try await session.connectPersonalSpace(on: server, provider: provider,
                username: "generated-user", appToken: "generated-token")
        }
        let local = browser.activeID
        try require(ApplicationWebDAV.shared.installGenerated(session, page: page, in: browser),
            "The ownCloud Personal space did not open as a native tab")
        guard let owner = browser.currentWebDAVTab else { throw Failure.invalid }
        let tab = browser.activeID
        if onlyIncomingShares {
            var opened: [URL] = []
            owner.browserLinkForVerification = { opened.append($0) }
            defer { owner.browserLinkForVerification = nil }
            let action = #selector(BrowserViewController.browseOpenCloudIncomingShares(_:))
            guard let window = browser.viewIfLoaded?.window else { throw Failure.invalid }
            @MainActor func select(_ choice: String) async throws {
                guard let item = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.go, target: browser)),
                      browser.validateMenuItem(item), NSApp.sendAction(action, to: browser, from: item) else { throw Failure.missingButton }
                try await wait("Choose a share in OpenCloud") { window.attachedSheet?.title == "Shared with Me in OpenCloud" }
                guard let content = window.attachedSheet?.contentView, let button = find(choice, in: content) else { throw Failure.missingButton }
                button.performClick(nil)
            }
            try await select("Cancel")
            try await wait("Cancel OpenCloud share review") { !owner.isLoading && window.attachedSheet == nil }
            let cancelledMountReads = await shareMounts.count
            try require(opened.isEmpty && cancelledMountReads == 0, "Cancel began opening a private link")
            try await select("Open in Browser")
            try await wait("Finish the selected OpenCloud link check") { !owner.isLoading && window.attachedSheet == nil }
            try require(opened.map(\.path) == ["/f/" + incomingID] && browser.activeID == tab && owner.page?.id == page.id,
                "OpenCloud did not hand off the checked private link: \(owner.actionStatus ?? "no status")")
            let counts = await (reportCatalogs.count, shareMounts.count)
            try require(counts == (4, 1), "The private link did not retain the catalog rechecks")
            browser.closeTab(id: tab)
            await ApplicationWebDAV.shared.closeAndDrain()
            try require(browser.activeID == local, "The OpenCloud tab did not close normally")
            return
        }
        if createsFolder {
            let state = root.appendingPathComponent("personal-space-folder-activity", isDirectory: true)
            try await PrivateStateDirectory(directory: state).prepare()
            owner.folderHistoryForVerification = .init(stateDirectory: state)
            if onlyNestedCreation {
                guard let index = page.items.firstIndex(where: { $0.name == "Reports" }) else { throw Failure.invalid }
                owner.listing.selectSourceIndex(index)
                browser.openSelection(nil)
                try await wait("Visit the checked Personal subfolder") { !owner.isLoading && owner.page?.folder.name == "Reports" }
            }
            let command = #selector(BrowserViewController.createFolder(_:))
            let menu = BrowserMenus.menu(.file, target: browser)
            guard let item = BrowserMenus.commandItem(command, in: menu) else { throw Failure.missingButton }
            try require(owner.page?.serverChanges == .previewCheckedChanges
                && browser.statusContext.stringValue.contains("Personal space · Can create folders")
                && !owner.canCreateFileCopy && browser.validateMenuItem(item),
                "Folder creation did not reach the checked Personal folder")
            func review() async throws -> NSView {
                try require(NSApp.sendAction(command, to: browser, from: item), "Open the controlled folder review")
                try await wait("Show the Personal space folder name review") {
                    browser.viewIfLoaded?.window?.attachedSheet?.contentView.map { find("Create Folder", in: $0) != nil } == true
                }
                guard let view = browser.viewIfLoaded?.window?.attachedSheet?.contentView else { throw Failure.missingButton }
                return view
            }
            func create(_ folderName: String) async throws {
                let view = try await review()
                guard let name = UIVerification.viewTree(from: view).compactMap({ $0 as? NSTextField })
                    .first(where: { $0.accessibilityLabel() == "Folder name" }),
                      let confirm = find("Create Folder", in: view) else { throw Failure.missingButton }
                name.stringValue = folderName
                name.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: name))
                try require(confirm.isEnabled, "The generated folder name refused")
                confirm.performClick(nil)
                try await wait("Settle the Personal space folder request") { !owner.isLoading && owner.actionStatus != nil }
            }
            guard let cancel = find("Cancel", in: try await review()) else { throw Failure.missingButton }
            cancel.performClick(nil)
            try await wait("Cancel the cloud folder review") { !owner.isLoading }
            try require(await creations.names.isEmpty, "Cancelling the Personal space folder review dispatched MKCOL")
            try await create(newFolderName)
            let stages = await creations.stages.joined(separator: ", ")
            try require(owner.page?.items.contains(where: { $0.name == newFolderName }) == true,
                "The Personal space listing omitted the new folder (\(stages), \(owner.actionStatus ?? "no status"))")
            try require(owner.actionStatus?.contains("accepted the request") == true, "The result overstated the creation identity")
            try require(await creations.names == [newFolderName], "More than one folder request was sent")
            guard let row = owner.page?.items.firstIndex(where: { $0.name == newFolderName }) else { throw Failure.invalid }
            owner.listing.selectSourceIndex(row)
            browser.openSelection(nil)
            try await wait("Open the newly listed folder normally") { !owner.isLoading && owner.page?.folder.name == newFolderName }
            try require(owner.page?.canCreateFolder == (provider == .ownCloudInfiniteScale)
                && !owner.canCreateFileCopy && owner.page?.items.isEmpty == true,
                "The newly checked listing did not reflect the provider's folder-only capability")
            if onlyNestedCreation {
                browser.goUp(nil)
                try await wait("Return to the recorded Personal parent") { !owner.isLoading && owner.page?.folder.name == "Reports" }
                try await create(pendingFolderName)
                try require(owner.hasFolderActivity && owner.actionStatus?.contains("Folder Activity") == true,
                    "The uncertain nested folder request did not retain its local record")
                browser.goUp(nil)
                try await wait("Return to the Personal root for Folder Activity") {
                    !owner.isLoading && owner.page?.folder.isRoot == true && owner.hasFolderActivity
                }
                guard let window = browser.viewIfLoaded?.window else { throw Failure.invalid }
                owner.reviewFolderActivity()
                try await wait("Show the recorded descendant in Folder Activity") {
                    window.attachedSheet?.contentView.map { find("Check Name", in: $0) != nil } == true
                }
                guard let view = window.attachedSheet?.contentView, let check = find("Check Name", in: view) else {
                    throw Failure.missingButton
                }
                let choices = UIVerification.viewTree(from: view).compactMap { $0 as? NSPopUpButton }
                try require(choices.contains(where: { $0.itemTitles == ["Reports / " + pendingFolderName] }),
                    "Root Folder Activity did not name the recorded descendant")
                check.performClick(nil)
                try await wait("Check the descendant without leaving the Personal root") {
                    !owner.isLoading && owner.actionStatus == "A folder currently uses this name. The original request is still unconfirmed."
                }
                let submitted = await creations.names
                let nameChecks = await creations.stages.filter { $0 == "checked pending name" }
                try require(owner.page?.folder.isRoot == true && owner.hasFolderActivity
                    && submitted == [newFolderName, pendingFolderName] && nameChecks.count == 1,
                    "Folder Activity did not retain the exact read-only descendant check")
            }
            browser.closeTab(id: tab)
            await ApplicationWebDAV.shared.closeAndDrain()
            try require(browser.activeID == local && !ApplicationWebDAV.shared.hasManagedSession, "Personal space folder creation did not drain")
            return
        }
        if onlyFolderTab {
            guard let folderIndex = page.items.firstIndex(where: { $0.name == "Reports" }) else { throw Failure.invalid }
            let command = #selector(BrowserViewController.openWebDAVFolderInNewTab(_:))
            guard let item = BrowserMenus.commandItem(command, in: BrowserMenus.menu(.file, target: browser)) else { throw Failure.missingButton }
            browser.focusBrowserContent()
            owner.listing.selectSourceIndex(folderIndex)
            try require(owner.page?.canCreateFolder == true && browser.validateMenuItem(item)
                && owner.table.contextMenuProvider?()?.item(withTitle: "Open Folder in New Tab") != nil,
                "The current Personal folder did not offer separate navigation")
            try require(NSApp.sendAction(command, to: browser, from: item), "Open the selected Personal folder in a new tab")
            try await wait("Show a separate Personal folder browser") {
                browser.activeID != tab && browser.currentWebDAVTab?.page?.folder.name == "Reports"
            }
            guard let child = browser.currentWebDAVTab else { throw Failure.invalid }
            try require(child !== owner && child.root.connectionID != owner.root.connectionID && child.reconnectIdentity == owner.reconnectIdentity
                && child.page?.items.map(\.name) == ["Notes.txt"] && child.page?.serverChanges == .readOnly
                && browser.breadcrumbLocations.count == 2 && browser.webDAVTabs[tab] === owner,
                "The separate folder did not preserve account, location and access scope")
            browser.closeTab(id: tab)
            let previous = child.page?.id
            child.refresh()
            try await wait("Refresh the Personal folder after closing the original tab") {
                !child.isLoading && child.page?.id != previous && child.page?.items.map(\.name) == ["Notes.txt"]
            }
            try require(await folderReads.count == 0, "Opening the Personal folder read a file body")
            browser.closeTab(id: browser.activeID)
            await ApplicationWebDAV.shared.closeAndDrain()
            try require(browser.activeID == local && !ApplicationWebDAV.shared.hasManagedSession, "Personal space tabs did not drain")
            return
        }
        try require(owner.table.numberOfRows == 1 && browser.statusContext.stringValue.contains("Personal space · Read-only")
            && !browser.commandEnabled(#selector(BrowserViewController.createFolder(_:))),
            "The ownCloud Personal space did not show its read-only capability")
        if onlySearch != nil {
            func checkSearch(on owner: WebDAVTabController) async throws {
                let action = #selector(BrowserViewController.findNamesInWebDAVAccount(_:))
                guard let menu = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.go, target: browser)) else { throw Failure.missingButton }
                try require(menu.title == "Find by Name in \(provider.name)…", "The space search menu did not name the active provider")
                defer { owner.filenameQueryForVerification = nil }
                owner.filenameQueryForVerification = { nil }
                try require(browser.validateMenuItem(menu) && NSApp.sendAction(action, to: browser, from: menu), "Open the space name search")
                try await wait("Cancel the name search") { !owner.isLoading }
                try require(await searchReports.count == 0, "Cancelling the search submitted a REPORT")
                owner.filenameQueryForVerification = { searchTerm }
                try require(NSApp.sendAction(action, to: browser, from: menu), "Submit the selected space’s names query")
                try await wait("Settle the space name search") { !owner.isLoading }
                let reportCount = await searchReports.count
                try require(owner.page?.folder.isSpaceNameSearch == true && owner.page?.isProjectSpace == projectSearch,
                    "The Personal name search did not open results (accepted reports: \(reportCount), \(owner.actionStatus ?? "no status"))")
                guard let found = owner.page, let row = found.items.first else { throw Failure.invalid }
                owner.listing.selectSourceIndex(0)
                try require(row.name == searchTerm + ".txt" && row.containingFolderNames == ["Reports"] && !row.canReadText
                    && !owner.canDownload && !owner.canOpenSelectedPersonalSpaceLink,
                    "The indexed result lacked its folder or offered a file action")
                browser.openSelection(nil)
                try await wait("Open the result’s checked current folder") {
                    !owner.isLoading && owner.page?.folder.name == "Reports" && owner.listing.selectedSourceIndices == [0]
                }
                let uniqueReport = await searchReports.count == 1, noFileBody = await folderReads.count == 0
                try require(uniqueReport && noFileBody,
                    "Opening a search result repeated the request or fetched the body")
            }
            if projectSearch {
                try await verifyPersonalSpaceProject(in: browser, personal: owner, originalTab: tab,
                    contents: projectContents, projectLookups: projectLookups) { project in
                        try await checkSearch(on: project)
                    }
            } else { try await checkSearch(on: owner) }
            browser.closeTab(id: tab)
            await ApplicationWebDAV.shared.closeAndDrain()
            try require(browser.activeID == local && !ApplicationWebDAV.shared.hasManagedSession, "The space name search did not drain")
            return
        }
        if onlyLinks || onlyProjectLinks {
            func checkLinks(on owner: WebDAVTabController, drive: String, rootNode: String) async throws {
                browser.focusBrowserContent()
                var handoff: URL?
                owner.browserLinkForVerification = { handoff = $0 }
                defer { owner.browserLinkForVerification = nil }
                let go = BrowserMenus.menu(.go, target: browser)
                let folderAction = #selector(BrowserViewController.openCurrentPersonalSpaceLink(_:))
                guard let folderMenu = BrowserMenus.commandItem(folderAction, in: go) else { throw Failure.missingButton }
                try require(browser.validateMenuItem(folderMenu) && NSApp.sendAction(folderAction, to: browser, from: folderMenu),
                    "Open the current space folder in the web interface")
                try await wait("Check the folder link") { !owner.isLoading && handoff != nil }
                try require(handoff?.path == "\(prefix)/f/\(drive)!\(rootNode)" && handoff?.host == host,
                    "The folder handoff escaped its checked space")
                owner.listing.selectSourceIndex(0)
                browser.openSelection(nil)
                try await wait("Open the checked space folder") { owner.page?.folder.name == "Reports" && !owner.isLoading }
                owner.listing.selectSourceIndex(0)
                let fileMenu = BrowserMenus.menu(.file, target: browser)
                let copyAction = #selector(BrowserViewController.copySelectedPersonalSpaceLink(_:))
                guard let copyMenu = BrowserMenus.commandItem(copyAction, in: fileMenu) else { throw Failure.missingButton }
                let board = NSPasteboard.withUniqueName(), previous = browser.transferPasteboard, writer = browser.clipboardWriter
                browser.transferPasteboard = board
                browser.clipboardWriter = { text, urls in BrowserClipboard.publish(text, urls: urls, to: board) }
                defer {
                    browser.transferPasteboard = previous
                    browser.clipboardWriter = writer
                    board.releaseGlobally()
                }
                try require(browser.validateMenuItem(copyMenu) && NSApp.sendAction(copyAction, to: browser, from: copyMenu),
                    "Copy the private link to one selected file")
                try await wait("Settle the selected file’s private link") { !owner.isLoading }
                let url = board.string(forType: .string).flatMap(URL.init(string:))
                try require(url?.host == host && url?.path == "\(prefix)/f/\(drive)!\(noteID)" && url?.query == nil,
                    "The copied private link contained an unexpected destination")
                try require(await folderReads.count == 0, "Checking a private link fetched the file body")
            }
            if onlyProjectLinks {
                try await verifyPersonalSpaceProject(in: browser, personal: owner, originalTab: tab,
                    contents: projectContents, projectLookups: projectLookups) { project in
                        try await checkLinks(on: project, drive: projectID, rootNode: projectNode)
                    }
            } else {
                try await checkLinks(on: owner, drive: driveID, rootNode: userID)
                if provider == .openCloud {
                    let action = #selector(BrowserViewController.showOpenCloudSharing(_:))
                    let file = BrowserMenus.menu(.file, target: browser)
                    guard let item = BrowserMenus.commandItem(action, in: file) else { throw Failure.missingButton }
                    var presented: NSAlert?
                    owner.openCloudSharingAlertForVerification = { presented = $0 }
                    defer { owner.openCloudSharingAlertForVerification = nil }
                    try require(browser.validateMenuItem(item)
                        && owner.table.contextMenuProvider?()?.item(withTitle: item.title) != nil
                        && NSApp.sendAction(action, to: browser, from: item),
                        "The selected OpenCloud file omitted its sharing details")
                    try await wait("Show OpenCloud sharing details") { presented != nil && !owner.isLoading }
                    guard let alert = presented, let grid = alert.accessoryView as? NSGridView else { throw Failure.invalid }
                    alert.layout()
                    let rendered = (0..<grid.numberOfRows).map { row in
                        (0..<grid.numberOfColumns).compactMap { column in
                            (grid.cell(atColumnIndex: column, rowIndex: row).contentView as? NSTextField)?.stringValue
                        }
                    }
                    try await UIVerification.snapshot(alert.window, to: root.appendingPathComponent("opencloud-sharing.png"))
                    let permissionsCount = await permissionsReads.count
                    try require(rendered == [["Personal space", "0 grants reported"], ["Reports", "1 grant reported · 1 link"],
                                             ["Notes.txt", "Unavailable"]] && permissionsCount == 3,
                        "OpenCloud sharing check had \(permissionsCount) permission responses and rows \(rendered)")
                    try require(await folderReads.count == 0, "OpenCloud sharing details fetched a file body")
                }
            }
            browser.closeTab(id: tab)
            await ApplicationWebDAV.shared.closeAndDrain()
            try require(browser.activeID == local && !ApplicationWebDAV.shared.hasManagedSession, "The space link handoff did not drain")
            return
        }
        if onlyTrash {
            try await verifyWebDAVTrash(in: browser, owner: owner, file: "Deleted Note.txt")
            try require(await folderReads.count == 0, "Opening or refreshing Personal space Trash read file data")
            browser.closeTab(id: tab)
            await ApplicationWebDAV.shared.closeAndDrain()
            try require(browser.activeID == local && !ApplicationWebDAV.shared.hasManagedSession, "The Personal space Trash tab did not drain")
            return
        }
        if streaming {
            owner.listing.selectSourceIndex(0)
            browser.openSelection(nil)
            try await wait("Open an identified Personal subfolder for streaming") { owner.page?.folder.name == "Reports" && !owner.isLoading }
            try await verifyLargeWebDAVDownload(in: browser, owner: owner, root: root, bytes: note,
                readCount: { await folderReads.count }, replacingRoot: { replaced in
                    if replaced { await rootReplacement.arm() }
                    else { await rootReplacement.reset() }
                })
            browser.closeTab(id: tab)
            await ApplicationWebDAV.shared.closeAndDrain()
            try require(browser.activeID == local && !ApplicationWebDAV.shared.hasManagedSession, "The streamed Personal tab did not drain")
            return
        }
        if streamingVersion {
            owner.listing.selectSourceIndex(0)
            browser.openSelection(nil)
            try await wait("Open an identified Personal subfolder for its version") { owner.page?.folder.name == "Reports" && !owner.isLoading }
            owner.listing.selectSourceIndex(0)
            browser.focusBrowserContent()
            try await verifyWebDAVVersionDownload(in: browser, owner: owner, root: root, bytes: prior,
                readCount: { await historicalReads.count }, replacingRoot: { replaced in
                    if replaced { await rootReplacement.arm() }
                    else { await rootReplacement.reset() }
                })
            browser.closeTab(id: tab)
            await ApplicationWebDAV.shared.closeAndDrain()
            try require(browser.activeID == local && !ApplicationWebDAV.shared.hasManagedSession, "The streamed Personal version did not drain")
            return
        }
        if streamingFolder {
            try await verifyWebDAVFolderDownload(in: browser, owner: owner, root: root, body: note, reads: folderReads,
                release: folderReadRelease, memberPath: ["Notes.txt"], replacingRoot: { replaced in
                    if replaced { await rootReplacement.arm() }
                    else { await rootReplacement.reset() }
                })
            browser.closeTab(id: tab)
            await ApplicationWebDAV.shared.closeAndDrain()
            try require(browser.activeID == local && !ApplicationWebDAV.shared.hasManagedSession, "The streamed Personal folder did not drain")
            return
        }
        if onlyProjectFolderTab {
            try await verifyPersonalSpaceProject(in: browser, personal: owner, originalTab: tab,
                contents: projectContents, projectLookups: projectLookups) { project in
                    let sourceTab = browser.activeID
                    project.listing.selectSourceIndex(0)
                    browser.focusBrowserContent()
                    let selector = #selector(BrowserViewController.openWebDAVFolderInNewTab(_:))
                    guard let menu = BrowserMenus.commandItem(selector, in: BrowserMenus.menu(.file, target: browser))
                    else { throw Failure.missingButton }
                    try require(browser.validateMenuItem(menu)
                        && project.table.contextMenuProvider?()?.item(withTitle: "Open Folder in New Tab") != nil
                        && NSApp.sendAction(selector, to: browser, from: menu), "The Project Space folder did not open independently")
                    try await wait("Open the independent Project Space folder") {
                        browser.activeID != sourceTab && browser.currentWebDAVTab?.page?.folder.name == "Reports"
                    }
                    guard let child = browser.currentWebDAVTab, let initial = child.page else { throw Failure.invalid }
                    let childTab = browser.activeID
                    defer { browser.closeTab(id: childTab) }
                    try require(initial.isProjectSpace && initial.serverChanges == .readOnly
                        && initial.reconnectIdentity == project.reconnectIdentity
                        && initial.folder.connectionID != project.root.connectionID
                        && initial.path.map(\.name) == ["Generated Project Space", "Reports"],
                        "The child tab lost its Project Space identity or read-only policy")
                    browser.closeTab(id: sourceTab)
                    child.refresh()
                    try await wait("Refresh the child after closing the source tab") {
                        !child.isLoading && child.page?.id != initial.id && child.page?.items.map(\.name) == ["Project.txt"]
                    }
                    let refreshed = child.page?.id
                    await rootReplacement.arm()
                    child.refresh()
                    try await wait("Refuse a replaced Project Space root") { !child.isLoading && child.failure != nil }
                    let reads = await folderReads.count
                    try require(child.page?.id == refreshed && !child.canCreateFolder && reads == 0,
                        "Refreshing the project rebound its root, added write authority or read a file body")
                }
            browser.closeTab(id: tab)
            await ApplicationWebDAV.shared.closeAndDrain()
            try require(browser.activeID == local && !ApplicationWebDAV.shared.hasManagedSession, "The Project Space tabs did not drain")
            return
        }
        if streamingProject {
            try await verifyPersonalSpaceProject(in: browser, personal: owner, originalTab: tab,
                contents: projectContents, projectLookups: projectLookups) { project in
                    try await verifyWebDAVFolderDownload(in: browser, owner: project, root: root, body: projectContents,
                        reads: folderReads, release: folderReadRelease, memberPath: ["Project.txt"], replacingRoot: { replaced in
                            if replaced { await rootReplacement.arm() }
                            else { await rootReplacement.reset() }
                        })
                }
            browser.closeTab(id: tab)
            await ApplicationWebDAV.shared.closeAndDrain()
            try require(browser.activeID == local && !ApplicationWebDAV.shared.hasManagedSession, "The Project Space did not drain")
            return
        }
        try await verifyPersonalSpaceProject(in: browser, personal: owner, originalTab: tab,
            contents: projectContents, projectLookups: projectLookups)
        owner.table.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)
        try await verifyWebDAVFolderDownload(in: browser, owner: owner, root: root, body: note, reads: folderReads,
            release: folderReadRelease, memberPath: ["Notes.txt"])
        browser.openSelection(nil)
        try await wait("ownCloud Personal subfolder") { owner.page?.folder.name == "Reports" && !owner.isLoading }
        owner.table.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)
        try require(!browser.commandEnabled(#selector(BrowserViewController.changeWebDAVFavorite(_:)))
            && !browser.commandEnabled(#selector(BrowserViewController.openWebDAVFavorites(_:)))
            && browser.commandEnabled(#selector(BrowserViewController.openWebDAVTrash(_:)))
            && browser.commandEnabled(#selector(BrowserViewController.downloadWebDAVSelection(_:))),
            "The ownCloud Personal file acquired an unrelated action or lost its checked Download")
        browser.openSelection(nil)
        try await wait("ownCloud standalone read-only snapshot") { owner.verifiedSnapshotContents?.encoded == note && !owner.isLoading }
        try await verifyWebDAVVersions(in: browser, owner: owner, filename: "Notes.txt", label: nil)
        try await verifyWebDAVVersionDownload(in: browser, owner: owner, root: root, bytes: prior,
            readCount: { await historicalReads.count })
        browser.closeTab(id: tab)
        await ApplicationWebDAV.shared.closeAndDrain()
        try require(browser.activeID == local && !ApplicationWebDAV.shared.hasManagedSession, "OwnCloud did not drain on close")
    }

    private static func verifyPersonalSpaceProject(in browser: BrowserViewController, personal owner: WebDAVTabController,
        originalTab: UUID, contents: Data, projectLookups: GeneratedProviderBodyReads,
        exercise: ((WebDAVTabController) async throws -> Void)? = nil) async throws {
        let action = #selector(BrowserViewController.browseWebDAVProjectSpaces(_:))
        let go = BrowserMenus.menu(.go, target: browser)
        guard let item = BrowserMenus.commandItem(action, in: go) else { throw Failure.missingButton }
        owner.projectChoiceForVerification = { _ in nil }
        defer { owner.projectChoiceForVerification = nil }
        try require(browser.validateMenuItem(item) && NSApp.sendAction(action, to: browser, from: item),
            "The Personal tab did not offer Project Spaces")
        try await wait("Cancel the Project Spaces chooser") { !owner.isLoading }
        try require(await projectLookups.count == 0 && browser.activeID == originalTab, "Cancel opened a project")
        owner.projectChoiceForVerification = { catalog in catalog.projects.first { $0.name == "Generated Project Space" }?.id }
        try require(NSApp.sendAction(action, to: browser, from: item), "The generated project did not dispatch")
        try await wait("Open the checked project in a new tab (\(owner.actionStatus ?? "no status"))") {
            browser.activeID != originalTab && browser.currentWebDAVTab?.page?.isProjectSpace == true
        }
        guard let project = browser.currentWebDAVTab else { throw Failure.invalid }
        let tab = browser.activeID
        try require(project.root.name == "Generated Project Space" && project.root.provider == owner.root.provider
            && browser.statusContext.stringValue.contains("Project Space · Read-only")
            && !browser.commandEnabled(action) && !browser.commandEnabled(#selector(BrowserViewController.createFolder(_:))),
            "The project tab lost its name or acquired an unrelated command")
        if let exercise { try await exercise(project) }
        else {
            project.listing.selectSourceIndex(0)
            browser.openSelection(nil)
            try await wait("Open exact project text read-only") { !project.isLoading && project.verifiedSnapshotContents?.encoded == contents }
            try require(await projectLookups.count == 1, "The project opened more than one root listing")
        }
        if browser.webDAVTabs[tab] != nil { browser.closeTab(id: tab) }
        try await wait("Return to the original Personal tab") {
            browser.activeID == originalTab && browser.currentWebDAVTab === owner && !owner.isLoading && owner.page?.folder.isRoot == true
        }
    }

    static func verifyCloudSorting(in browser: BrowserViewController, root: URL) async throws {
        let listing = CloudFileListingView(frame: .init(x: 0, y: 0, width: 750, height: 200))
        let entries: [CloudFileListingView.Row] = [
            .init(name: "Report 10", isFolder: false, byteCount: 4, modifiedAt: Date(timeIntervalSince1970: 10), location: "/Jan"),
            .init(name: "Folder", isFolder: true, byteCount: nil, modifiedAt: nil, location: "/Mar"),
            .init(name: "Report 2", isFolder: false, byteCount: 2, modifiedAt: Date(timeIntervalSince1970: 20), location: "/Feb"),
        ]
        listing.show(entries, in: .directory(root), locationTitle: "Folder")
        func order() -> [Int] {
            (0..<listing.table.numberOfRows).compactMap { listing.sourceIndex(for: $0) }
        }
        func sort(_ key: String, ascending: Bool) throws {
            guard let key = listing.table.tableColumn(withIdentifier: .init(key))?.sortDescriptorPrototype?.key else {
                throw Failure.invalid
            }
            listing.table.sortDescriptors = [NSSortDescriptor(key: key, ascending: ascending)]
        }
        try require(order() == [0, 1, 2], "A new cloud listing changed the provider order")
        listing.selectSourceIndex(0)
        try require(listing.statusDetails == ["3 items", "1 file selected", FileSizeText.string(4)],
            "The listing did not use the selected file's reported size in the footer")
        let revision = listing.selectionRevision
        try sort("name", ascending: true)
        try require(order() == [1, 2, 0] && listing.selectedSourceIndex == 0 && listing.selectionRevision != revision,
            "Cloud name sort did not keep the selected source or numeric names")
        let name = listing.table.tableColumn(withIdentifier: .init("name"))
        let folder = listing.tableView(listing.table, viewFor: name, row: 0) as? NSTableCellView
        let size = listing.table.tableColumn(withIdentifier: .init("size"))
        let fileSize = listing.tableView(listing.table, viewFor: size, row: 1) as? NSTableCellView
        try require(folder?.textField?.stringValue == "Folder" && folder?.textField?.alignment == .left
            && folder?.imageView?.image != nil && fileSize?.textField?.alignment == .right,
            "The cloud listing did not reuse native file cell alignment or icons")
        try sort("size", ascending: false)
        try require(order() == [0, 2, 1] && listing.selectedSourceIndex == 0, "Cloud size sort moved an unknown first or changed selection")
        try sort("modified", ascending: false)
        try require(order() == [2, 0, 1] && listing.selectedSourceIndex == 0, "Cloud date sort lost the selected source")
        listing.filterNames("Report")
        try require(order() == [2, 0] && listing.selectedSourceIndex == 0, "Cloud filtering lost its current order or selection")
        listing.filterNames("")
        listing.selectSourceIndex(1)
        try require(listing.statusDetails == ["3 items", "1 folder selected"], "The folder was assigned a file size")
        listing.selectSourceIndices([0, 1])
        try require(listing.statusDetails == ["3 items", "2 selected"], "The footer lost its group selection count")
        listing.selectSourceIndices([0, 2])
        try require(listing.statusDetails == ["3 items", "2 selected", "\(FileSizeText.string(6)) total"],
            "The footer did not total the two selected file sizes")
        try require(FileSizeText.completeTotal(of: [Int64.max, 1]) == nil
            && FileSizeText.completeTotal(of: [1, nil as Int64?]) == nil
            && FileSizeText.completeTotal(of: [1, -1]) == nil,
            "An invalid, unknown or overflowing selected size produced a total")
        listing.selectSourceIndex(0)
        try sort("location", ascending: false)
        try require(order() == [1, 0, 2] && listing.selectedSourceIndex == 0, "Cloud containing-folder sort changed the selected source")
        listing.show(entries, in: .directory(root.appendingPathComponent("next")), locationTitle: nil)
        try require(order() == [0, 1, 2] && listing.selectedSourceIndex == nil, "A hidden sort key or stale selection survived navigation")

        let fixture = DriveFixture()
        let drive = try await generatedPickerDriveTab(fixture)
        try require(browser.installGoogleDriveTab(drive), "The generated Drive tab could not open")
        let tabID = browser.activeID
        defer { browser.closeTab(id: tabID) }
        try await wait("Google Drive page for sorting") { drive.page?.browserPath == [drive.root] && !drive.busy }
        guard let page = drive.page, let nameColumn = drive.table.tableColumn(withIdentifier: .init("name")),
              let sizeColumn = drive.table.tableColumn(withIdentifier: .init("size")),
              let nameKey = nameColumn.sortDescriptorPrototype?.key, let sizeKey = sizeColumn.sortDescriptorPrototype?.key,
              let sampleRow = page.items.firstIndex(where: { $0.id == "text_fixture" }),
              let folderRow = page.items.firstIndex(where: { $0.id == "child_fixture" }) else { throw Failure.invalid }
        func driveName(at row: Int) -> String? {
            (drive.tableView(drive.table, viewFor: nameColumn, row: row) as? NSTableCellView)?.textField?.stringValue
        }
        let requests = await fixture.requestCount
        drive.table.selectRowIndexes(IndexSet([sampleRow, folderRow]), byExtendingSelection: false)
        drive.table.sortDescriptors = [NSSortDescriptor(key: nameKey, ascending: false)]
        try require((0..<drive.table.numberOfRows).compactMap(driveName(at:)) == ["Sample.txt", "Generated Sheet", "Generated Child"]
            && drive.table.selectedRowIndexes == IndexSet([0, 2]) && drive.selectedFileSizeTotal == nil,
            "Drive sorting changed the checked rows or assigned a size to the folder")
        drive.table.sortDescriptors = [NSSortDescriptor(key: sizeKey, ascending: true)]
        try require(driveName(at: 0) == "Sample.txt" && drive.table.numberOfSelectedRows == 2,
            "Drive size sorting did not keep unknown sizes after the checked file")
        drive.filterPage("Sample")
        try require(drive.table.numberOfRows == 1 && drive.selected?.id == "text_fixture" && drive.page?.id == page.id,
            "Drive sort and filtering lost the checked file or fetched another page")
        try require(await fixture.requestCount == requests, "Sorting or filtering the loaded Drive rows fetched provider data")
    }
}
#endif
