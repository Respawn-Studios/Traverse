import CryptoKit
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage
@_spi(ApplicationOwnership) @_spi(ArchiveProduction) import ArchiveStorage
@_spi(ApplicationOwnership) import ExplorerCore
@_spi(ArchiveProduction) import FileOperations
import Foundation

/// Metadata for the selected Shared Drive. A checked file can request a

@_spi(ApplicationOwnership)
extension GoogleDriveSession {
    /// Changes one user-specific flag on the file represented by a native row.
    /// A lost response is reconciled with a metadata read, never a second PATCH.
    public func setStarred(_ starred: Bool, id: String, in page: GoogleDriveFolderPage,
                           confirming present: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> GoogleDriveStarOutcome {
        let current = generation
        guard activeStarChanges[id] == nil, let captured = connection else { throw GoogleDriveFailure.changed }
        let fromStarred = page.isStarredCollection && !starred
        let selected = try itemForRead(id: id, in: page, connection: captured, allowingCollection: fromStarred)
        guard fromStarred || selected.folder?.current.browserLocation != nil,
              page.allowsChangingStar(selected.item),
              let original = selected.item.starred, original != starred else { throw GoogleDriveFailure.unsupportedItem }
        activeStarChanges[id] = current
        defer { if activeStarChanges[id] == current { activeStarChanges[id] = nil } }

        let connection = try await prepareConnection(captured, generation: current)
        let before = try await observeReadItem(selected, grant: connection.grant, for: .star, generation: current)
        guard before.name.utf8.elementsEqual(selected.item.name.utf8), before.isFolder == selected.item.isFolder,
              let prior = before.starred else { throw GoogleDriveFailure.changed }
        try await validateBrowserRoute(selected.folder, connection: connection, generation: current)
        if prior == starred { return .confirmed }

        var request = URLRequest(url: Self.fileURL(id, query: [.init(name: "fields", value: "id,starred")]))
        request.httpMethod = "PATCH"
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["starred": starred])
        let authorizedRequest = try authorized(request, grant: connection.grant)
        guard await present() else { throw GoogleDriveFailure.changed }
        try checkReadSelection(selected, generation: current)
        _ = try? await transport.send(authorizedRequest, limit: 4_096)

        do {
            try checkReadSelection(selected, generation: current)
            let after = try await metadata(id, grant: connection.grant, for: fromStarred ? .starRemovalReadback : .star, in: selected.parent)
            try await validateBrowserRoute(selected.folder, connection: connection, generation: current)
            try checkReadSelection(selected, generation: current)
            // A successful removal leaves the Starred listing; match the same
            // non-Shared-Drive item and check the new flag directly.
            if fromStarred, after.driveId != nil || after.sharedDriveVersion == nil { return .needsRefresh }
            guard after.name.utf8.elementsEqual(before.name.utf8), after.mimeType == before.mimeType,
                  after.starred == starred else { return .needsRefresh }
            return .confirmed
        } catch { return .needsRefresh }
    }

    public func inspectFolderColors(id: String, in page: GoogleDriveFolderPage) async throws -> GoogleDriveFolderColorReview {
        guard pending == nil, let captured = connection, captured.grant.access == .account else {
            throw GoogleDriveFailure.unsupportedItem
        }
        let selected = try itemForRead(id: id, in: page, connection: captured)
        guard page.allowsChangingFolderColor(selected.item), let revision = selected.item.folderColorRevision,
              selected.folder?.current.browserLocation != nil else { throw GoogleDriveFailure.unsupportedItem }
        let current = generation
        let connection = try await prepareConnection(captured, generation: current)
        let prior = try await observeReadItem(selected, grant: connection.grant, for: .folderColor, generation: current)
        guard prior.folderColorRevision == revision, prior.name.utf8.elementsEqual(selected.item.name.utf8) else {
            throw GoogleDriveFailure.changed
        }
        let palette = try await folderColorPalette(for: connection)
        try await validateBrowserRoute(selected.folder, connection: connection, generation: current)
        let after = try await observeReadItem(selected, grant: connection.grant, for: .folderColor, generation: current)
        guard pending == nil, after.folderColorRevision == revision, after.name.utf8.elementsEqual(prior.name.utf8) else {
            throw GoogleDriveFailure.changed
        }
        let offer = UUID()
        offeredFolderColor = offer
        return .init(currentColor: revision.color, palette: palette, revision: revision, id: offer, itemID: id,
            pageID: page.id, account: connection.binding, generation: current)
    }

    /// A color-only change never retries a PATCH. A separate GET checks the
    /// folder's current color, including when the server response was lost.
    public func changeFolderColor(_ color: GoogleDriveFolderColor, from review: GoogleDriveFolderColorReview,
        in page: GoogleDriveFolderPage, confirming present: @escaping @MainActor @Sendable () -> Bool) async throws -> Bool {
        guard offeredFolderColor == review.id else { throw GoogleDriveFailure.changed }
        offeredFolderColor = nil
        guard let captured = connection, captured.grant.access == .account, captured.binding == review.account,
              generation == review.generation, page.id == review.pageID, pending == nil,
              review.palette.contains(color), review.currentColor != color else { throw GoogleDriveFailure.changed }
        let selected = try itemForRead(id: review.itemID, in: page, connection: captured)
        guard page.allowsChangingFolderColor(selected.item), selected.item.folderColorRevision == review.revision else {
            throw GoogleDriveFailure.changed
        }
        let current = generation, attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let connection = try await prepareConnection(captured, generation: current)
        try await validateBrowserRoute(selected.folder, connection: connection, generation: current)
        let before = try await observeReadItem(selected, grant: connection.grant, for: .folderColor, generation: current)
        guard before.folderColorRevision == review.revision, before.name.utf8.elementsEqual(selected.item.name.utf8)
        else { throw GoogleDriveFailure.changed }
        var request = URLRequest(url: Self.fileURL(review.itemID, query: [.init(name: "fields", value: "id,folderColorRgb")]))
        request.httpMethod = "PATCH"
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["folderColorRgb": color.hex])
        let authorizedRequest = try authorized(request, grant: connection.grant)
        guard await present(), pending == attempt else { throw GoogleDriveFailure.changed }
        try checkReadSelection(selected, generation: current)
        _ = try? await transport.send(authorizedRequest, limit: 4_096)

        do {
            try await validateBrowserRoute(selected.folder, connection: connection, generation: current)
            let after = try await observeReadItem(selected, grant: connection.grant, for: .folderColor, generation: current)
            return after.folderColorRevision?.color == color && after.name.utf8.elementsEqual(before.name.utf8)
        } catch { return false }
    }

    func folderColorPalette(for connection: Connection) async throws -> [GoogleDriveFolderColor] {
        struct Reply: Decodable {
            struct User: Decodable { let permissionId: String }
            let user: User
            let folderColorPalette: [String]
        }
        let url = Self.driveURL("/drive/v3/about", query: [.init(name: "fields", value: "user(permissionId),folderColorPalette")])
        let body = try await send(url, grant: connection.grant, limit: 8 << 10)
        guard let reply = try? JSONDecoder().decode(Reply.self, from: body), (1...48).contains(reply.folderColorPalette.count)
        else { throw GoogleDriveFailure.folderColorsUnavailable }
        guard reply.user.permissionId == connection.account else { throw GoogleDriveFailure.accountChanged }
        let colors = reply.folderColorPalette.compactMap(GoogleDriveFolderColor.init)
        guard colors.count == reply.folderColorPalette.count, Set(colors).count == colors.count
        else { throw GoogleDriveFailure.folderColorsUnavailable }
        return colors
    }

    public func observeRename(id: String, in page: GoogleDriveFolderPage) async throws -> GoogleDriveRenameSelection {
        if page.isSharedDriveBrowser {
            let read = try beginSharedDriveItemRead(id: id, in: page)
            defer { finishSharedDriveRead(read.scope) }
            guard page.namePrefix == nil, !page.starredOnly,
                  let listed = read.selected.renameObservation(inSharedDrive: read.scope.drive.id, requiringPermission: true) else {
                throw GoogleDriveFailure.unsupportedItem
            }
            let live = try await prepareConnection(read.scope.connection, generation: read.scope.generation)
            try await requireSharedRenameBaseline(listed, in: read, grant: live.grant)
            return .init(item: listed, folderID: read.scope.folder.id, sharedDriveID: read.scope.drive.id,
                         accountBinding: live.binding, page: page.id, session: read.scope.generation)
        }
        guard pending == nil, let captured = connection, captured.grant.access == .account else {
            throw GoogleDriveFailure.unsupportedItem
        }
        let target = try itemForRead(id: id, in: page, connection: captured)
        guard let listed = target.item.renameWitness, let parent = target.parent,
              page.showsAccountDrive, !page.isSharedDriveBrowser, !page.isAccountCollection,
              page.namePrefix == nil, !page.starredOnly, target.folder?.current.browserLocation != nil else {
            throw GoogleDriveFailure.unsupportedItem
        }
        let current = generation, attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let live = try await prepareConnection(captured, generation: current)
        try await validateBrowserRoute(target.folder, connection: live, generation: current)
        try await requireRenameBaseline(listed, for: target, connection: live, generation: current)
        return .init(item: listed, folderID: parent, sharedDriveID: nil, accountBinding: live.binding, page: page.id, session: current)
    }

    public func rename(_ selection: GoogleDriveRenameSelection, to name: String, in page: GoogleDriveFolderPage,
                       history: GoogleDriveRenameHistory) async throws -> GoogleDriveRenameOutcome {
        guard GoogleDriveCopyHistory.validName(name), name != selection.name else { throw GoogleDriveFailure.invalidRenameName }
        if selection.sharedDriveID != nil { return try await renameSharedDriveItem(selection, to: name, in: page, history: history) }
        guard pending == nil, let captured = connection, captured.grant.access == .account,
              captured.binding == selection.accountBinding, generation == selection.session, page.id == selection.page else {
            throw GoogleDriveFailure.changed
        }
        let target = try itemForRead(id: selection.item.id, in: page, connection: captured)
        guard target.parent == selection.folderID, target.item.renameWitness == selection.item else { throw GoogleDriveFailure.changed }
        let current = generation, attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let live = try await prepareConnection(captured, generation: current)
        let intent = GoogleDriveRenameIntent(id: attempt, accountBinding: live.binding,
            folderID: selection.folderID, item: selection.item, name: name, sharedDriveID: nil)
        try await requireVacantOwnedItemName(intent.name, in: intent.folderID, grant: live.grant)
        try checkReadSelection(target, generation: current)
        return try await submitRename(intent, grant: live.grant, history: history) {
            try await validateBrowserRoute(target.folder, connection: live, generation: current)
            try await requireVacantOwnedItemName(intent.name, in: intent.folderID, grant: live.grant)
            try await requireRenameBaseline(intent.item, for: target, connection: live, generation: current)
        } observe: {
            try await checkRecordedRename(intent, in: target.folder, connection: live, generation: current)
        }
    }

    func renameSharedDriveItem(_ selection: GoogleDriveRenameSelection, to name: String, in page: GoogleDriveFolderPage,
                                       history: GoogleDriveRenameHistory) async throws -> GoogleDriveRenameOutcome {
        let read = try beginSharedDriveItemRead(id: selection.item.id, in: page)
        defer { finishSharedDriveRead(read.scope) }
        let scope = read.scope
        guard page.namePrefix == nil, !page.starredOnly, page.id == selection.page, scope.generation == selection.session,
              scope.connection.binding == selection.accountBinding, scope.drive.id == selection.sharedDriveID,
              scope.folder.id == selection.folderID,
              read.selected.renameObservation(inSharedDrive: scope.drive.id, requiringPermission: true) == selection.item else {
            throw GoogleDriveFailure.changed
        }
        let live = try await prepareConnection(scope.connection, generation: scope.generation)
        let intent = GoogleDriveRenameIntent(id: scope.attempt, accountBinding: live.binding,
            folderID: selection.folderID, item: selection.item, name: name, sharedDriveID: scope.drive.id)
        try await requireVacantSharedDriveName(name, in: scope, grant: live.grant)
        return try await submitRename(intent, grant: live.grant, history: history) {
            try await requireVacantSharedDriveName(name, in: scope, grant: live.grant)
            try await requireSharedRenameBaseline(intent.item, in: read, grant: live.grant)
        } observe: {
            try await checkRecordedSharedRename(intent, in: scope, grant: live.grant)
        }
    }

    func submitRename(_ intent: GoogleDriveRenameIntent, grant: Grant, history: GoogleDriveRenameHistory,
                              revalidate: () async throws -> Void,
                              observe: () async throws -> RecordedRenameState) async throws -> GoogleDriveRenameOutcome {
        var query: [URLQueryItem] = [.init(name: "fields", value: "id,name,version")]
        if intent.sharedDriveID != nil { query.append(.init(name: "supportsAllDrives", value: "true")) }
        var request = URLRequest(url: Self.fileURL(intent.item.id, query: query))
        request.httpMethod = "PATCH"
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["name": intent.name])
        let authorizedRequest = try authorized(request, grant: grant)
        let receipt = try await history.add(intent)
        do {
            try await revalidate()
            guard grant.isCurrent else { throw GoogleDriveFailure.changed }
            try Task.checkCancellation()
        } catch {
            do { try await history.retire(receipt) }
            catch { return .notSubmittedWithPendingRecord }
            throw error
        }

        // Update the name of this ID once. Drive permits duplicate names and
        // does not document a version precondition for this metadata request.
        _ = try? await transport.send(authorizedRequest, limit: 4_096)
        do {
            let state = try await observe()
            guard state == .requestedName else { return .needsReview }
            return .requestedNameVisible(privateRecordPending: await retireKnownRename(receipt, history: history))
        } catch { return .needsReview }
    }

    public func verifyRename(_ review: GoogleDriveRenameReview, in page: GoogleDriveFolderPage,
                             history: GoogleDriveRenameHistory) async throws -> GoogleDriveRenameReviewOutcome {
        guard pending == nil, let captured = connection, captured.binding == review.intent.accountBinding else {
            throw GoogleDriveFailure.accountChanged
        }
        let intent = review.intent
        if let drive = intent.sharedDriveID {
            let scope = try beginSharedDriveRead(in: page)
            defer { finishSharedDriveRead(scope) }
            guard scope.drive.id == drive, scope.folder.id == intent.folderID else { throw GoogleDriveFailure.changed }
            let record = try await history.reserveReview(review)
            let live = try await prepareConnection(scope.connection, generation: scope.generation)
            switch try await checkRecordedSharedRename(intent, in: scope, grant: live.grant) {
            case .requestedName:
                return .requestedNameVisible(privateRecordPending: await retireKnownRename(record, history: history))
            case .priorName: return .originalNameVisible
            case .uncertain: return .needsReview
            }
        }
        guard !page.isSharedDriveBrowser, !page.isAccountCollection, let listed = listing(for: page),
              try accountCopyFolder(in: page, connection: captured)?.id == intent.folderID else { throw GoogleDriveFailure.changed }
        let current = generation, attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let record = try await history.reserveReview(review)
        let live = try await prepareConnection(captured, generation: current)
        switch try await checkRecordedRename(intent, in: listed, connection: live, generation: current) {
        case .requestedName:
            return .requestedNameVisible(privateRecordPending: await retireKnownRename(record, history: history))
        case .priorName: return .originalNameVisible
        case .uncertain: return .needsReview
        }
    }

    func requireVacantOwnedItemName(_ name: String, in folderID: String, grant: Grant) async throws {
        let predicate = "name = '\(Self.escapedQueryText(name))'"
        let response = try await listChildren(of: folderID, constraints: [predicate],
            fields: "id,name,mimeType,parents,driveId,trashed,isAppAuthorized", token: nil, grant: grant)
        guard let returned = response.files, response.nextPageToken == nil, response.incompleteSearch != true else {
            throw GoogleDriveFailure.changed
        }
        let matches = try Self.checkedChildren(response, of: folderID, access: .account) {
            $0.name.utf8.elementsEqual(name.utf8)
        }
        guard matches.count == returned.count else { throw GoogleDriveFailure.changed }
        guard matches.isEmpty else { throw GoogleDriveFailure.copyNameTaken }
    }

    func requireRenameBaseline(_ listed: GoogleDriveItemRevision, for target: FileReadSelection, connection: Connection,
                                       generation current: UUID) async throws {
        let file = try await observeReadItem(target, grant: connection.grant, for: .rename, generation: current)
        guard file.renameObservation(requiringPermission: true) == listed,
              file.name.utf8.elementsEqual(listed.name.utf8) else { throw GoogleDriveFailure.changed }
    }

    func requireSharedRenameBaseline(_ listed: GoogleDriveItemRevision, in read: SharedDriveItemRead,
                                             grant: Grant) async throws {
        let scope = read.scope
        try requireSharedDriveRead(scope)
        let before = try await observeSharedDrive(scope.shown.route.trail, grant: grant) { try requireSharedDriveRead(scope) }
        let item = try await observeSharedDriveItem(read, grant: grant,
            fields: Self.sharedDriveFileFacts + ",headRevisionId,capabilities(canRename)")
        let after = try await observeSharedDrive(scope.shown.route.trail, grant: grant) { try requireSharedDriveRead(scope) }
        guard before == after, item.renameObservation(inSharedDrive: scope.drive.id, requiringPermission: true) == listed,
              item.name.utf8.elementsEqual(listed.name.utf8) else { throw GoogleDriveFailure.changed }
    }

    enum RecordedRenameState { case requestedName, priorName, uncertain }

    func checkRecordedRename(_ intent: GoogleDriveRenameIntent, in folder: FolderListing?,
                                     connection: Connection, generation current: UUID) async throws -> RecordedRenameState {
        guard folder?.current.id == intent.folderID, connection.binding == intent.accountBinding else { throw GoogleDriveFailure.changed }
        try await validateBrowserRoute(folder, connection: connection, generation: current)
        let live = try await metadata(intent.item.id, grant: connection.grant, for: .rename, in: intent.folderID)
        try await validateBrowserRoute(folder, connection: connection, generation: current)
        try checkFolderSelection(folder, generation: current)
        return Self.recordedRenameState(intent, item: live.renameObservation())
    }

    func checkRecordedSharedRename(_ intent: GoogleDriveRenameIntent, in scope: SharedDriveRead,
                                           grant: Grant) async throws -> RecordedRenameState {
        guard scope.drive.id == intent.sharedDriveID, scope.folder.id == intent.folderID,
              scope.connection.binding == intent.accountBinding else { throw GoogleDriveFailure.changed }
        try requireSharedDriveRead(scope)
        let before = try await observeSharedDrive(scope.shown.route.trail, grant: grant) { try requireSharedDriveRead(scope) }
        let url = Self.fileURL(intent.item.id, query: [.init(name: "supportsAllDrives", value: "true"),
            .init(name: "fields", value: Self.sharedDriveFileFacts + ",headRevisionId")])
        let bytes = try await send(url, grant: grant, limit: 32 << 10)
        try requireSharedDriveRead(scope)
        let file = try JSONDecoder().decode(Metadata.self, from: bytes)
        guard file.isVisible(to: .account), file.id == intent.item.id,
              file.isChild(of: scope.folder.id, inSharedDrive: scope.drive.id) else { return .uncertain }
        let after = try await observeSharedDrive(scope.shown.route.trail, grant: grant) { try requireSharedDriveRead(scope) }
        guard before == after else { return .uncertain }
        return Self.recordedRenameState(intent, item: file.renameObservation(inSharedDrive: scope.drive.id))
    }

    static func recordedRenameState(_ intent: GoogleDriveRenameIntent,
                                            item: GoogleDriveItemRevision?) -> RecordedRenameState {
        guard let item, item.identifiesSameItem(as: intent.item) else { return .uncertain }
        if item.name.utf8.elementsEqual(intent.name.utf8), item.version > intent.item.version { return .requestedName }
        if item.name.utf8.elementsEqual(intent.item.name.utf8), item.version >= intent.item.version { return .priorName }
        return .uncertain
    }

    /// Reports any private record still needing review after a verified name.
    func retireKnownRename(_ receipt: GoogleDriveRenameHistory.Reservation, history: GoogleDriveRenameHistory) async -> Bool {
        do { try await history.retire(receipt); return false }
        catch { return true }
    }

    public func selectedBrowserLink(id: String, in page: GoogleDriveFolderPage? = nil) async throws -> URL {
        if let page, page.isSharedDriveBrowser {
            let observed = try await inspectSharedDriveItem(id: id, in: page, additionalFields: "webViewLink")
            return try Self.checkedBrowserLink(observed.file)
        }
        guard let captured = connection, pending == nil else { throw GoogleDriveFailure.unsupportedItem }
        let target = try itemForRead(id: id, in: page, connection: captured, allowingCollection: true)
        let current = generation, attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let connection = try await prepareConnection(captured, generation: current)
        try await validateBrowserRoute(target.folder, connection: connection, generation: current)
        let file = try await observeReadItem(target, grant: connection.grant, for: .browserLink, generation: current)
        try await validateBrowserRoute(target.folder, connection: connection, generation: current)
        guard file.isFolder == target.item.isFolder else { throw GoogleDriveFailure.browserLinkUnavailable }
        return try Self.checkedBrowserLink(file)
    }

    static func checkedBrowserLink(_ file: Metadata) throws -> URL {
        guard file.mimeType != "application/vnd.google-apps.shortcut", let value = file.webViewLink,
              let link = browserLink(value, for: file.id, isFolder: file.isFolder) else {
            throw GoogleDriveFailure.browserLinkUnavailable
        }
        return link
    }

    public func selectedItemProperties(id: String, in page: GoogleDriveFolderPage) async throws -> GoogleDriveItemProperties {
        if page.isSharedDriveBrowser { return try await selectedSharedDriveProperties(id: id, in: page) }
        guard let captured = connection, pending == nil else { throw GoogleDriveFailure.unsupportedItem }
        let target = try itemForRead(id: id, in: page, connection: captured, allowingCollection: true)
        guard target.collection != nil || target.folder?.current.browserLocation != nil else { throw GoogleDriveFailure.unsupportedItem }
        let current = generation, attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let connection = try await prepareConnection(captured, generation: current)
        try await validateBrowserRoute(target.folder, connection: connection, generation: current)
        let includesMedia = connection.grant.access == .account && target.collection == nil && target.item.sharingVersion != nil
        let file = try await observeReadItem(target, grant: connection.grant,
            for: includesMedia ? .propertiesWithMedia : .properties, generation: current)
        try await validateBrowserRoute(target.folder, connection: connection, generation: current)
        let starred: Bool? = switch target.collection?.collection {
        case .starred: true
        case .sharedWithMe, .recent, .trash: nil
        case nil: file.starred
        }
        let item = file.propertiesItem(starred: starred, collection: target.collection?.collection)
        guard item.name.utf8.elementsEqual(target.item.name.utf8), item.isFolder == target.item.isFolder,
              item.workspaceKind == target.item.workspaceKind else { throw GoogleDriveFailure.changed }
        return .init(item: item, containingFolder: page.path, mediaType: file.displayedMediaType, reportedSHA256: file.storedSHA256,
            createdAt: file.createdAt, ownedByAccount: file.ownedByMe, canDownload: file.capabilities?.canDownload,
            canAddChildren: target.collection == nil ? file.capabilities?.canAddChildren : nil,
            accountCollection: target.collection?.collection, media: includesMedia && file.sharedDriveVersion == target.item.sharingVersion
                ? file.reportedMedia : nil)
    }

    func selectedSharedDriveProperties(id: String, in page: GoogleDriveFolderPage) async throws -> GoogleDriveItemProperties {
        let (file, driveName) = try await inspectSharedDriveItem(id: id, in: page,
            additionalFields: "createdTime,sha256Checksum,\(Self.itemStorageFields),capabilities(canDownload),\(GoogleDriveItemProperties.Media.fields)")
        return .init(item: file.propertiesItem(starred: nil), containingFolder: page.path, mediaType: file.displayedMediaType,
            reportedSHA256: file.storedSHA256,
            createdAt: file.createdAt, ownedByAccount: nil, canDownload: file.capabilities?.canDownload,
            canAddChildren: nil, sharedDriveName: driveName, media: file.sharedDriveVersion == nil ? nil : file.reportedMedia)
    }

    public func selectedItemSharing(id: String, in page: GoogleDriveFolderPage) async throws -> GoogleDriveSharingReport {
        let report = try await selectedItemReport(id: id, in: page, unavailable: .sharingDetailsUnavailable) { grant, inSharedDrive in
            try await sharingPage(for: id, grant: grant, inSharedDrive: inSharedDrive)
        }
        return try .decode(report.data, inheritedPermissionsDisabled: report.inheritedPermissionsDisabled,
                           canCheckAccessRequests: report.canShare)
    }

    public func selectedItemAccessRequests(id: String, in page: GoogleDriveFolderPage) async throws -> GoogleDriveAccessRequests {
        let report = try await selectedItemReport(id: id, in: page, unavailable: .accessRequestsUnavailable,
                                                  requiresSharing: true) { grant, _ in
            let url = Self.driveURL("/drive/v3/files/\(id)/accessproposals", query: [
                .init(name: "fields", value: GoogleDriveAccessRequests.fields),
                .init(name: "pageSize", value: String(GoogleDriveAccessRequests.pageSize))
            ])
            return try await send(url, grant: grant, limit: GoogleDriveAccessRequests.maximumBytes)
        }
        return try .decode(report.data, fileID: id)
    }

    public func selectedItemComments(id: String, in page: GoogleDriveFolderPage) async throws -> GoogleDriveCommentReport {
        guard let item = page.items.first(where: { $0.id == id }), page.canReadComments(on: item) else {
            throw GoogleDriveFailure.commentsUnavailable
        }
        let report = try await selectedItemReport(id: id, in: page, unavailable: .commentsUnavailable) { grant, _ in
            let url = Self.driveURL("/drive/v3/files/\(id)/comments", query: [
                .init(name: "fields", value: GoogleDriveCommentReport.fields),
                .init(name: "includeDeleted", value: "false"),
                .init(name: "pageSize", value: String(GoogleDriveCommentReport.maximumEntries))
            ])
            return try await send(url, grant: grant, limit: GoogleDriveCommentReport.maximumBytes)
        }
        return try .decode(report.data)
    }

    func selectedItemReport(id: String, in page: GoogleDriveFolderPage, unavailable: GoogleDriveFailure, requiresSharing: Bool = false,
                                    fetch: (Grant, Bool) async throws -> Data) async throws
        -> (data: Data, inheritedPermissionsDisabled: Bool?, canShare: Bool) {
        guard pending == nil, let item = page.items.first(where: { $0.id == id }),
              page.canReadSharing(of: item), let version = item.sharingVersion,
              let captured = connection, captured.grant.access == .account else {
            throw unavailable
        }
        if page.isSharedDriveBrowser {
            let read = try beginSharedDriveItemRead(id: id, in: page)
            let scope = read.scope
            defer { finishSharedDriveRead(scope) }
            let live = try await prepareConnection(scope.connection, generation: scope.generation)
            let trail = scope.shown.route.trail
            let fields = Self.sharedDriveFileFacts + ",inheritedPermissionsDisabled,capabilities(canShare)"
            let before = try await observeSharedDrive(trail, grant: live.grant) { try requireSharedDriveRead(scope) }
            let file = try await observeSharedDriveItem(read, grant: live.grant, fields: fields)
            if requiresSharing, file.capabilities?.canShare != true { throw unavailable }
            let data = try await fetch(live.grant, true)
            let after = try await observeSharedDrive(trail, grant: live.grant) { try requireSharedDriveRead(scope) }
            let checked = try await observeSharedDriveItem(read, grant: live.grant, fields: fields)
            guard before == after, file.inheritedPermissionsDisabled == checked.inheritedPermissionsDisabled else {
                throw GoogleDriveFailure.changed
            }
            let canShare = file.capabilities?.canShare == true && checked.capabilities?.canShare == true
            if requiresSharing, !canShare { throw unavailable }
            return (data, checked.inheritedPermissionsDisabled, canShare)
        }
        let target = try itemForRead(id: id, in: page, connection: captured)
        guard target.folder?.current.browserLocation != nil, target.item.sharingVersion == version else { throw GoogleDriveFailure.changed }
        let current = generation, attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let live = try await prepareConnection(captured, generation: current)
        try await validateBrowserRoute(target.folder, connection: live, generation: current)
        func observe() async throws -> Metadata {
            let file = try await observeReadItem(target, grant: live.grant, for: .sharingDetails, generation: current)
            guard file.sharedDriveVersion == version, file.name.utf8.elementsEqual(item.name.utf8),
                  file.isFolder == item.isFolder, file.item.workspaceKind == item.workspaceKind
            else { throw GoogleDriveFailure.changed }
            return file
        }
        let before = try await observe()
        if requiresSharing, before.capabilities?.canShare != true { throw unavailable }
        let data = try await fetch(live.grant, false)
        try await validateBrowserRoute(target.folder, connection: live, generation: current)
        let after = try await observe()
        guard before.inheritedPermissionsDisabled == after.inheritedPermissionsDisabled, before.mimeType == after.mimeType else {
            throw GoogleDriveFailure.changed
        }
        let canShare = before.capabilities?.canShare == true && after.capabilities?.canShare == true
        if requiresSharing, !canShare { throw unavailable }
        return (data, after.inheritedPermissionsDisabled, canShare)
    }

    func sharingPage(for id: String, grant: Grant, inSharedDrive: Bool) async throws -> Data {
        var query: [URLQueryItem] = [
            .init(name: "fields", value: "permissions(id,type,role,displayName,emailAddress,domain,allowFileDiscovery,expirationTime,permissionDetails(inherited),deleted,view,pendingOwner),nextPageToken"),
            .init(name: "includePermissionsForView", value: "published"),
            .init(name: "pageSize", value: String(GoogleDriveSharingReport.pageSize))
        ]
        if inSharedDrive { query.append(.init(name: "supportsAllDrives", value: "true")) }
        let url = Self.driveURL("/drive/v3/files/\(id)/permissions", query: query)
        return try await send(url, grant: grant, limit: GoogleDriveSharingReport.maximumBytes)
    }

    func inspectSharedDriveItem(id: String, in page: GoogleDriveFolderPage,
                                        additionalFields: String) async throws -> (file: Metadata, driveName: String) {
        let read = try beginSharedDriveItemRead(id: id, in: page)
        defer { finishSharedDriveRead(read.scope) }
        let live = try await prepareConnection(read.scope.connection, generation: read.scope.generation)
        try requireSharedDriveRead(read.scope)
        let before = try await observeSharedDrive(read.scope.shown.route.trail, grant: live.grant) { try requireSharedDriveRead(read.scope) }
        let file = try await observeSharedDriveItem(read, grant: live.grant, fields: Self.sharedDriveFileFacts + "," + additionalFields)
        let after = try await observeSharedDrive(read.scope.shown.route.trail, grant: live.grant) { try requireSharedDriveRead(read.scope) }
        guard after == before else { throw GoogleDriveFailure.changed }
        return (file, read.scope.drive.name)
    }

    func beginSharedDriveItemRead(id: String, in page: GoogleDriveFolderPage) throws -> SharedDriveItemRead {
        let scope = try beginSharedDriveRead(in: page)
        do { return try scope.selecting(id) }
        catch {
            finishSharedDriveRead(scope)
            throw error
        }
    }

    func beginSharedDriveRead(in page: GoogleDriveFolderPage) throws -> SharedDriveRead {
        guard pending == nil, let captured = connection, let shown = displayedSharedDrivePage(page, for: captured),
              sharedDriveBrowsers[shown.route.location.browserID]?.pending == nil else {
            throw GoogleDriveFailure.changed
        }
        guard let drive = shown.route.trail.first, let folder = shown.route.trail.last else {
            throw GoogleDriveFailure.unsupportedItem
        }
        let attempt = UUID()
        sharedDriveBrowsers[shown.route.location.browserID]?.pending = attempt
        return .init(shown: shown, drive: drive, folder: folder, connection: captured,
                     generation: generation, attempt: attempt)
    }

    func displayedSharedDrivePage(_ page: GoogleDriveFolderPage, for connection: Connection) -> SharedDrivePage? {
        guard connection.grant.access == .account, let location = page.browserPath.last,
              let browser = sharedDriveBrowsers[location.browserID], browser.accountBinding == connection.binding,
              let shown = browser.displayed, shown.page.id == page.id, shown.route.location == location else { return nil }
        return shown
    }

    func requireSharedDriveRead(_ read: SharedDriveRead) throws {
        _ = try requireConnection(read.connection.binding, generation: read.generation)
        guard sharedDriveBrowsers[read.browserID]?.pending == read.attempt,
              sharedDriveBrowsers[read.browserID]?.displayed?.page.id == read.shown.page.id else { throw CancellationError() }
    }

    func finishSharedDriveRead(_ read: SharedDriveRead) {
        if sharedDriveBrowsers[read.browserID]?.pending == read.attempt { sharedDriveBrowsers[read.browserID]?.pending = nil }
    }

    func observeSharedDriveItem(_ read: SharedDriveItemRead, grant: Grant, fields: String) async throws -> Metadata {
        try requireSharedDriveRead(read.scope)
        let selected = read.selected
        let requiresStar = read.scope.shown.page.starredOnly
        let checkedFields = requiresStar && !fields.split(separator: ",").contains("starred") ? fields + ",starred" : fields
        let url = Self.fileURL(selected.id, query: [.init(name: "supportsAllDrives", value: "true"), .init(name: "fields", value: checkedFields)])
        let bytes = try await send(url, grant: grant, limit: 32 << 10)
        try requireSharedDriveRead(read.scope)
        guard let file = try? JSONDecoder().decode(Metadata.self, from: bytes), file.isVisible(to: .account),
              file.id == selected.id, file.isChild(of: read.scope.folder.id, inSharedDrive: read.scope.drive.id),
              file.name.utf8.elementsEqual(selected.name.utf8), file.mimeType == selected.mimeType,
              file.sharedDriveVersion == selected.sharedDriveVersion,
              file.size == selected.size, file.modifiedTime == selected.modifiedTime,
              !requiresStar || file.starred == true else {
            throw GoogleDriveFailure.changed
        }
        return file
    }

    public func observeGoogleDocForEditing(id: String, in page: GoogleDriveFolderPage? = nil) async throws -> GoogleDocsEditCapture {
        guard pending == nil, let captured = connection else { throw GoogleDriveFailure.unsupportedItem }
        let target = try editableDocTarget(id: id, in: page, connection: captured)
        let current = generation, attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let connection = try await prepareConnection(captured, generation: current)
        let observed = try await observeEditableDocument(target, connection: connection, generation: current)
        return .init(revision: observed.revision, session: current, accountBinding: connection.binding, page: page)
    }

    public func prepareGoogleDocInsertion(in capture: GoogleDocsEditCapture, text: String, atUTF16 offset: Int) throws -> GoogleDocsPreparedEdit {
        try offerGoogleDocEdit(in: capture) { try capture.revision.inserting(text, atUTF16: offset) }
    }

    public func prepareGoogleDocReplacement(in capture: GoogleDocsEditCapture, text: String, paragraph: Int = 0)
        throws -> GoogleDocsPreparedEdit {
        try offerGoogleDocEdit(in: capture) { try capture.revision.replacingParagraph(with: text, at: paragraph) }
    }

    func offerGoogleDocEdit(in capture: GoogleDocsEditCapture,
        makeEdit: () throws -> GoogleDocsTextRevision.Edit) throws -> GoogleDocsPreparedEdit {
        guard pending == nil, let connection, generation == capture.session,
              connection.binding == capture.accountBinding else { throw GoogleDriveFailure.changed }
        _ = try editableDocTarget(id: capture.revision.documentID, in: capture.page, connection: connection)
        let edit = try makeEdit()
        let attempt = UUID()
        offeredDocumentEdit = attempt
        return .init(capture: capture, edit: edit, id: attempt)
    }

    public static func validGoogleDocInsertionText(_ text: String) -> Bool { GoogleDocsTextRevision.validInsertionText(text) }
    public static func validGoogleDocReplacementText(_ text: String) -> Bool { GoogleDocsTextRevision.validReplacementText(text) }

    public func applyGoogleDocInsertion(_ plan: GoogleDocsPreparedEdit, history: GoogleDocsEditHistory) async throws -> GoogleDocsEditOutcome {
        guard plan.edit.removedLength == nil else { throw GoogleDriveFailure.unsupportedItem }
        return try await applyGoogleDocEdit(plan, history: history)
    }

    public func applyGoogleDocReplacement(_ plan: GoogleDocsPreparedEdit, history: GoogleDocsEditHistory) async throws -> GoogleDocsEditOutcome {
        guard plan.edit.removedLength != nil else { throw GoogleDriveFailure.unsupportedItem }
        return try await applyGoogleDocEdit(plan, history: history)
    }

    func applyGoogleDocEdit(_ plan: GoogleDocsPreparedEdit, history: GoogleDocsEditHistory) async throws -> GoogleDocsEditOutcome {
        let original = plan.capture.revision, edit = plan.edit
        guard pending == nil, let captured = connection, generation == plan.capture.session,
              captured.binding == plan.capture.accountBinding, offeredDocumentEdit == plan.id else { throw GoogleDriveFailure.changed }
        let target = try editableDocTarget(id: original.documentID, in: plan.capture.page, connection: captured)
        offeredDocumentEdit = nil
        let current = generation
        pending = plan.id
        defer { if pending == plan.id { pending = nil } }

        let connection = try await prepareConnection(captured, generation: current)
        let fresh = try await observeEditableDocument(target, connection: connection, generation: current)
        guard fresh.revision.revisionID == original.revisionID,
              fresh.revision.digest == edit.beforeDigest else { throw GoogleDriveFailure.changed }
        let request = try original.batchRequest(for: edit)
        let intent = GoogleDocsEditIntent(version: edit.historyVersion, id: plan.id, accountBinding: connection.binding,
            documentID: original.documentID, tabID: edit.tabID, beforeRevision: original.revisionID,
            index: edit.index, length: edit.text.utf16.count, beforeDigest: edit.beforeDigest, expectedDigest: edit.expectedDigest,
            removedLength: edit.removedLength)
        let receipt = try await history.begin(intent)
        defer { withExtendedLifetime(receipt) {} }

        let authorizedRequest: URLRequest
        do {
            try checkFolderSelection(target.folder, generation: current)
            let beforeSend = try await metadata(original.documentID, grant: connection.grant, for: .documentEdit, in: target.parent)
            guard beforeSend.canEditDocument, beforeSend.name.utf8.elementsEqual(target.item.name.utf8),
                  beforeSend.version == fresh.version else { throw GoogleDriveFailure.changed }
            try await validateBrowserRoute(target.folder, connection: connection, generation: current)
            try check(generation: current)
            authorizedRequest = try authorized(request, grant: connection.grant)
        } catch {
            if await Self.clearEdit(receipt, history: history) { throw error }
            return .rejected(privateReviewPending: true)
        }

        switch await transport.submitDocumentEdit(authorizedRequest) {
        case .rejected:
            return .rejected(privateReviewPending: !(await Self.clearEdit(receipt, history: history)))
        case .unconfirmed:
            return .unconfirmed
        case .accepted(let response):
            guard let accepted = original.acknowledgedRevision(response, requestCount: edit.requestCount) else { return .acceptedNeedsReview }
            let acknowledged: GoogleDocsEditHistory.Reservation
            do {
                let record = Task.detached(priority: .utility) { try await history.acknowledge(receipt, at: accepted) }
                acknowledged = try await record.value
                try check(generation: current)
                let observed = try await observeEditableDocument(target, connection: connection, generation: current).revision
                guard observed.revisionID == accepted, observed.tabID == intent.tabID, observed.digest == intent.expectedDigest else {
                    return .acceptedNeedsReview
                }
            } catch { return .acceptedNeedsReview }
            return .verified(privateReviewPending: !(await Self.clearEdit(acknowledged, history: history)))
        }
    }

    public func reviewGoogleDocInsertion(id: String, in page: GoogleDriveFolderPage? = nil,
                                         history: GoogleDocsEditHistory) async throws -> GoogleDocsColdReview {
        guard pending == nil, let captured = connection else { throw GoogleDriveFailure.unsupportedItem }
        let target = try editableDocTarget(id: id, in: page, connection: captured)
        let current = generation, attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let lookup = try await history.reserveExisting(accountBinding: captured.binding, documentID: id)
        try checkFolderSelection(target.folder, generation: current)
        let receipt: GoogleDocsEditHistory.Reservation
        switch lookup {
        case .missing: return .noRecordedEdit
        case .inProgress: return .editInProgress
        case .reserved(let reserved): receipt = reserved
        }
        defer { withExtendedLifetime(receipt) {} }
        let connection = try await prepareConnection(captured, generation: current)
        let observed = try await observeEditableDocument(target, connection: connection, generation: current).revision
        let record = receipt.record, intent = record.intent
        guard observed.tabID == intent.tabID else { return .needsReview }
        let digest = observed.digest
        if let accepted = record.acceptedRevision, observed.revisionID == accepted, digest == intent.expectedDigest {
            return .verified(privateReviewPending: !(await Self.clearEdit(receipt, history: history)))
        }
        // Google’s opaque revision ID can rotate even if the document is unchanged.
        if observed.revisionID != intent.beforeRevision, digest != intent.beforeDigest {
            return .dismissalAvailable(.init(record: record, recordIdentity: receipt.identity, session: current,
                pageID: page?.id, revision: observed.revisionID, digest: digest))
        }
        if record.acceptedRevision == nil {
            if digest == intent.expectedDigest { return .expectedEditPresentUnconfirmed }
            if observed.revisionID == intent.beforeRevision, digest == intent.beforeDigest { return .priorRevisionStillVisible }
        }
        return .needsReview
    }

    public func dismissGoogleDocEdit(_ offer: GoogleDocsEditDismissal, in page: GoogleDriveFolderPage? = nil,
                                    history: GoogleDocsEditHistory) async throws {
        let intent = offer.record.intent
        guard let captured = connection, captured.binding == intent.accountBinding else { throw GoogleDriveFailure.accountChanged }
        guard pending == nil, generation == offer.session, page?.id == offer.pageID else { throw GoogleDriveFailure.changed }
        let target = try editableDocTarget(id: intent.documentID, in: page, connection: captured)
        let current = generation, attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        guard case .reserved(let receipt) = try await history.reserveExisting(accountBinding: captured.binding, documentID: intent.documentID),
              receipt.record == offer.record, receipt.identity == offer.recordIdentity else { throw GoogleDriveFailure.changed }
        let live = try requireConnection(captured.binding, generation: current)
        let latest = try await observeEditableDocument(target, connection: live, generation: current).revision
        guard latest.tabID == intent.tabID, latest.revisionID == offer.revision, latest.digest == offer.digest else {
            throw GoogleDriveFailure.changed
        }
        try checkFolderSelection(target.folder, generation: current)
        try await history.retire(receipt)
    }

    func editableDocTarget(id: String, in page: GoogleDriveFolderPage?, connection: Connection) throws -> FileReadSelection {
        let target = try itemForRead(id: id, in: page, connection: connection)
        guard target.item.textRepresentation == .googleDocsMarkdown else { throw GoogleDriveFailure.unsupportedItem }
        return target
    }

    func observeEditableDocument(_ target: FileReadSelection, connection: Connection,
                                         generation current: UUID) async throws -> (revision: GoogleDocsTextRevision, version: String) {
        let item = target.item, grant = connection.grant
        try await validateBrowserRoute(target.folder, connection: connection, generation: current)
        let before = try await metadata(item.id, grant: grant, for: .documentEdit, in: target.parent)
        try checkFolderSelection(target.folder, generation: current)
        guard before.canEditDocument, before.name.utf8.elementsEqual(item.name.utf8),
              let version = before.version, !version.isEmpty else { throw GoogleDriveFailure.unsupportedItem }
        let data = try await send(GoogleDocsTextRevision.observationURL(documentID: item.id), grant: grant,
                                  limit: GoogleDocsTextRevision.maximumResponseBytes)
        try checkFolderSelection(target.folder, generation: current)
        let document = try GoogleDocsTextRevision.decode(data, expecting: item.id)
        let after = try await metadata(item.id, grant: grant, for: .documentEdit, in: target.parent)
        try await validateBrowserRoute(target.folder, connection: connection, generation: current)
        guard after.canEditDocument, after.version == version,
              after.name.utf8.elementsEqual(item.name.utf8) else { throw GoogleDriveFailure.changed }
        return (document, version)
    }

    static func clearEdit(_ receipt: GoogleDocsEditHistory.Reservation, history: GoogleDocsEditHistory) async -> Bool {
        // Settling a known result is private bookkeeping. Cancellation of
        // the presentation must not turn it back into a possible submission.
        let job = Task.detached(priority: .utility) { try await history.retire(receipt) }
        return (try? await job.value) != nil
    }

}
