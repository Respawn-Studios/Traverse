import CryptoKit
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage
@_spi(ApplicationOwnership) @_spi(ArchiveProduction) import ArchiveStorage
@_spi(ApplicationOwnership) import ExplorerCore
import FileOperations
import Foundation
import os


extension OneDriveGraph {
    func priorVersions(of file: Item, in folder: OneDriveFolderLocation)
        async throws -> (current: OneDriveVersionMetadata, versions: [OneDrivePriorVersion], isIncomplete: Bool) {
        try await checkSelectedItem(file, in: folder, stagedDownload: file.witness == nil)
        let path = itemPath(file) + "/versions"
        let current = try await currentVersion(of: file)
        let reply: Collection<OneDriveListedVersion> = try await get(Self.url(path), limit: 256 << 10)
        guard reply.value.count <= 256 else { throw OneDriveFailure.responseLimit }
        var seen = Set<String>()
        var incomplete = reply.continuation != nil
        var earlier: [OneDrivePriorVersion] = []
        for version in reply.value {
            let row = version.metadata
            guard OneDriveVersionMetadata.validID(row.id), seen.insert(row.id).inserted else { throw OneDriveFailure.changed }
            if row.id == current.id {
                guard row.size.map({ $0 == current.size }) ?? true,
                      row.lastModifiedDateTime.map({ $0 == current.lastModifiedDateTime }) ?? true
                else { throw OneDriveFailure.changed }
                continue
            }
            guard let timestamp = row.timestamp, row.size.map({ $0 >= 0 }) ?? true, earlier.count < 20 else {
                incomplete = true
                continue
            }
            earlier.append(.init(timestamp: timestamp, modifiedBy: version.modifiedBy, metadata: row))
        }
        guard try await currentVersion(of: file) == current else { throw OneDriveFailure.changed }
        try await checkSelectedItem(file, in: folder, stagedDownload: file.witness == nil)
        return (current, earlier, incomplete)
    }

    func currentVersion(of file: Item) async throws -> OneDriveVersionMetadata {
        let result: OneDriveVersionMetadata = try await get(Self.url(itemPath(file) + "/versions/current"), limit: 64 << 10)
        guard OneDriveVersionMetadata.validID(result.id), let length = (file.witness ?? file.stagedWitness)?.length,
              result.size == Int64(length)
        else { throw OneDriveFailure.changed }
        return result
    }

    func checkPriorVersion(_ version: OneDrivePriorVersion, current: OneDriveVersionMetadata, of file: Item,
                           in folder: OneDriveFolderLocation, requiringUnshared: Bool = false) async throws {
        guard try await currentVersion(of: file) == current, version.metadata.id != current.id,
              OneDriveVersionMetadata.validID(version.metadata.id) else { throw OneDriveFailure.changed }
        let path = itemPath(file) + "/versions/" + version.metadata.id
        let found: OneDriveVersionMetadata = try await get(Self.url(path), limit: 64 << 10)
        guard found == version.metadata else { throw OneDriveFailure.changed }
        try await checkSelectedItem(file, in: folder, requiringUnshared: requiringUnshared, stagedDownload: file.witness == nil)
    }

    func readPriorVersion(_ version: OneDrivePriorVersion, of file: Item,
                          upTo limit: Int = OneDriveSession.maximumTextBytes) async throws -> Data {
        guard let length = version.byteCount, (0...Int64(limit)).contains(length) else { throw OneDriveFailure.unsupportedFile }
        return try await readContent(at: priorContentPath(version, of: file), length: Int(length))
    }

    func priorContentPath(_ version: OneDrivePriorVersion, of file: Item) throws -> String {
        guard OneDriveVersionMetadata.validID(version.metadata.id) else { throw OneDriveFailure.unsupportedFile }
        return itemPath(file) + "/versions/" + version.metadata.id + "/content"
    }

    func prepareVersionRestore(_ earlier: OneDrivePriorVersion, current: OneDriveVersionMetadata, of file: Item,
                               in folder: OneDriveFolderLocation) async throws -> OneDriveVersionRestoration {
        let limit = OneDriveSession.maximumVersionRestoreBytes
        guard allowsChanges, let source = file.renameRevision, current.supportsRestore(upTo: limit), earlier.canRestore
        else { throw OneDriveFailure.changesUnavailable }
        try await checkPriorVersion(earlier, current: current, of: file, in: folder, requiringUnshared: true)
        let priorBytes = try await readPriorVersion(earlier, of: file, upTo: limit)
        let currentBytes = try await read(file, in: folder, atMost: limit, requiringUnshared: true)
        try await checkPriorVersion(earlier, current: current, of: file, in: folder, requiringUnshared: true)
        guard priorBytes != currentBytes, Int64(currentBytes.count) == current.size else { throw OneDriveFailure.changed }
        let textLimit = OneDriveSession.maximumTextBytes
        let text = priorBytes.count <= textLimit && currentBytes.count <= textLimit
            && (try? TextDocumentValue.original(priorBytes)) != nil && (try? TextDocumentValue.original(currentBytes)) != nil
        return .init(source: source, current: current, currentSHA256: Data(SHA256.hash(data: currentBytes)),
            earlier: earlier.metadata, earlierSHA256: Data(SHA256.hash(data: priorBytes)), contents: text ? nil : .storedFile)
    }

    func submitVersionRestore(_ intent: OneDrivePublicationIntent, in folder: OneDriveFolderLocation) async throws {
        guard allowsChanges, let restore = intent.versionRestore, restore.isValid, intent.account == account, intent.matches(folder),
              isChildID(restore.source.itemID, in: folder) else { throw OneDriveFailure.changesUnavailable }
        let path = "/v1.0/drives/\(driveID)/items/\(restore.source.itemID)/versions/\(restore.earlier.id)/restoreVersion"
        var request = try Self.graphRequest(Self.url(path), bearer: bearer, expires: expires)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        guard Self.isVersionRestoreRequest(request) else { throw OneDriveFailure.invalidConfiguration }
        try Task.checkCancellation()
        let reply = try await send(request, 0)
        guard reply.status == 204, reply.body.isEmpty else { throw OneDriveFailure.apiStatus(reply.status) }
    }

    func versionRestoreState(_ intent: OneDrivePublicationIntent, in folder: OneDriveFolderLocation)
        async throws -> OneDrivePublicationState {
        guard let restore = intent.versionRestore, restore.isValid, let savedAt = restore.current.timestamp,
              intent.account == account, intent.matches(folder), try await validate(folder),
              case .item(let file) = try await checkName(intent.name, in: folder),
              file.id == restore.source.itemID, file.name.utf8.elementsEqual(intent.name.utf8),
              let revision = file.renameRevision, !revision.isFolder else { return .versionRestoreUnconfirmed }
        let current = try await currentVersion(of: file)
        let before = current == restore.current && file.matchesOriginalRevision(restore.source)
        if !before {
            guard current.supportsRestore(upTo: restore.maximumBytes), current.id != restore.current.id, current.id != restore.earlier.id,
                  current.size == restore.earlier.size, revision.itemTag != restore.source.itemTag
            else { return .versionRestoreUnconfirmed }
        }
        let bytes = try await read(file, in: folder, atMost: restore.maximumBytes, requiringUnshared: true)
        guard Data(SHA256.hash(data: bytes)) == (before ? restore.currentSHA256 : restore.earlierSHA256)
        else { return .versionRestoreUnconfirmed }
        if !before {
            let previous = OneDrivePriorVersion(timestamp: savedAt, modifiedBy: nil, metadata: restore.current)
            try await checkPriorVersion(previous, current: current, of: file, in: folder, requiringUnshared: true)
            let previousBytes = try await readPriorVersion(previous, of: file, upTo: restore.maximumBytes)
            guard Data(SHA256.hash(data: previousBytes)) == restore.currentSHA256 else { return .versionRestoreUnconfirmed }
            try await checkPriorVersion(previous, current: current, of: file, in: folder, requiringUnshared: true)
        }
        guard try await currentVersion(of: file) == current,
              case .item(let after) = try await checkName(intent.name, in: folder), after.matchesOriginalRevision(revision),
              try await validate(folder) else { return .versionRestoreUnconfirmed }
        return before ? .preRestoreVersionVisible : .earlierVersionRestored
    }

    func receivePriorVersion(_ version: OneDrivePriorVersion, of file: Item, length: Int, into spool: ProviderTransferSpool,
        receiving receive: Stream, confirming current: @escaping @MainActor @Sendable () -> Bool,
        progress: (@Sendable (Int, Int) async -> Void)?) async throws {
        guard version.requiresDownloadStaging, version.byteCount == Int64(length) else { throw OneDriveFailure.unsupportedFile }
        try await receiveContent(at: priorContentPath(version, of: file), length: length, receiving: receive,
            confirming: current, progress: progress) { bytes, offset in
            try await spool.append(bytes, offset: offset)
        }
    }
}

extension OneDriveGraph {
    struct StorageReply: Decodable {
        struct Quota: Decodable {
            let used: Int64?
            let remaining: Int64?
            let total: Int64?
            let deleted: Int64?
            let state: String?

            var status: OneDriveStorageStatus? {
                let counts = [used, remaining, total].compactMap { $0 }
                let parsedState = state.flatMap(OneDriveStorageStatus.State.init(rawValue:))
                guard (!counts.isEmpty || parsedState != nil),
                      counts.allSatisfy({ $0 >= 0 }),
                      (total ?? 0) == 0 || (remaining ?? 0) <= (total ?? Int64.max),
                      (deleted ?? 0) >= 0 else { return nil }
                return .init(used: used, remaining: remaining, total: total, recycleBinBytes: deleted,
                             state: parsedState)
            }
        }
        let id: String
        let driveType: String
        let quota: Quota?
    }

    struct CreateFolderArgument: Encodable {
        struct Folder: Encodable {}
        enum CodingKeys: String, CodingKey {
            case name, folder
            case conflict = "@microsoft.graph.conflictBehavior"
        }
        let name: String
        let folder = Folder()
        let conflict = "fail"
    }

    struct ErrorReply: Decodable {
        struct Failure: Decodable { let code: String }
        let error: Failure
    }

    struct PermissionEntry: Decodable {
        let id: String
        let roles: [String]
        let inheritedFrom: ItemReply.Facet?
        let expiration: Date?
        let hasPassword: Bool?

        private enum Field: String, CodingKey { case id, roles, inheritedFrom, expirationDateTime, hasPassword }

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: Field.self)
            id = try values.decode(String.self, forKey: .id)
            roles = try values.decode([String].self, forKey: .roles)
            inheritedFrom = try values.decodeIfPresent(ItemReply.Facet.self, forKey: .inheritedFrom)
            hasPassword = try? values.decode(Bool.self, forKey: .hasPassword)
            expiration = (try? values.decode(String.self, forKey: .expirationDateTime)).flatMap { time in
                // Graph uses DateTime.MinValue to report no expiration.
                guard (20...48).contains(time.utf8.count), !time.hasPrefix("0001-") else { return nil }
                return try? Date.ISO8601FormatStyle(includingFractionalSeconds: time.contains(".")).parse(time)
            }
        }
    }

    struct MoveArgument: Codable {
        struct ParentReference: Codable { let id: String }
        let parentReference: ParentReference
    }

    struct CreateUploadArgument: Encodable {
        struct Item: Encodable {
            enum CodingKeys: String, CodingKey {
                case conflict = "@microsoft.graph.conflictBehavior"
                case name
            }
            let conflict = "fail"
            let name: String
        }
        let item: Item
    }

    struct UploadSessionReply: Decodable {
        let uploadUrl: String
        let expirationDateTime: String
        let nextExpectedRanges: [String]?
    }

    struct UploadProgressReply: Decodable {
        let expirationDateTime: String
        let nextExpectedRanges: [String]
    }

    struct UploadAddress: Sendable, CustomReflectable {
        let url: URL
        let expiration: Date
        var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }
    }

    enum FolderSlot: Sendable { case vacant, item(Item), other }
    enum PublicationReply: Sendable { case occupied, accepted(Item) }
    enum StagedUploadReply: Sendable { case progress(UploadAddress), occupied, accepted(String) }
    static let uploadPartBytes = 5 << 20
    enum RenameReply: Sendable { case sourceChanged, occupied, accepted }

    func checkStorage() async throws -> OneDriveStorageStatus {
        let report: StorageReply = try await get(Self.url("/v1.0/drives/\(driveID)", fields: "id,driveType,quota"), limit: 32 << 10)
        guard Self.matchesDriveID(report.id, driveID), report.driveType == driveKind.rawValue, let quota = report.quota else { throw OneDriveFailure.changed }
        guard let status = quota.status else { throw OneDriveFailure.unexpectedReply }
        return status
    }

    func checkSharing(of selection: Item, in folder: OneDriveFolderLocation) async throws -> OneDriveSharingSummary {
        func recheck(includingPublication: Bool) async throws -> OneDrivePublicationStatus? {
            try await validate(folder)
            let current = try await observeItem(selection.id, in: folder, observingFolder: selection.isFolder,
                includingPublication: includingPublication)
            guard let tag = selection.metadataTag, current.metadataTag == tag, !current.isPending,
                  current.name.utf8.elementsEqual(selection.name.utf8) else { throw OneDriveFailure.changed }
            return current.publication
        }
        let publication = try await recheck(includingPublication: !selection.isFolder)
        let path = itemPath(selection) + "/permissions"
        let fields = "id,roles,inheritedFrom,expirationDateTime,hasPassword"
        let first = Self.url(path, fields: fields)
        var address = first, visited: Set<URL> = [first]
        var permissions: [PermissionEntry] = [], permissionIDs = Set<String>(), hasMore = false
        var currentPublication = publication
        for page in 1...4 {
            try Task.checkCancellation()
            let response: Collection<PermissionEntry> = try await get(address, limit: 128 << 10)
            guard response.value.count <= 100, response.value.allSatisfy({ entry in
                (1...256).contains(entry.id.utf8.count) && (1...16).contains(entry.roles.count)
                    && entry.roles.allSatisfy { (1...64).contains($0.utf8.count) }
                    && permissionIDs.insert(entry.id).inserted
            }) else { throw OneDriveFailure.unexpectedReply }
            permissions.append(contentsOf: response.value)
            currentPublication = try await recheck(includingPublication: !selection.isFolder)
            hasMore = response.continuation != nil
            guard page < 4, let link = response.continuation,
                  let next = Self.sharingContinuation(link, from: first, fields: fields), visited.insert(next).inserted
            else { break }
            address = next
        }
        let canEdit = permissions.count(where: { $0.roles.contains("write") })
        let canRead = permissions.count(where: { !$0.roles.contains("write") && $0.roles.contains("read") })
        let expirations = permissions.compactMap(\.expiration)
        return .init(count: permissions.count, canEdit: canEdit, canRead: canRead, other: permissions.count - canEdit - canRead,
            reportedInherited: permissions.count(where: { $0.inheritedFrom != nil }),
            reportedExpirations: expirations.count, firstReportedExpiration: expirations.min(),
            reportedPasswordProtection: permissions.count(where: { $0.hasPassword == true }), hasMore: hasMore,
            publication: currentPublication)
    }

    static func sharingContinuation(_ text: String, from first: URL, fields: String) -> URL? {
        // The original projection keeps links, recipients and share tokens out
        // of the requested reply. Use the full nextLink only for the same query.
        guard (1...8_192).contains(text.utf8.count), text.utf8.allSatisfy({ (33...126).contains($0) }),
              let url = URL(string: text), url.absoluteString == text, isGraphURL(url),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.percentEncodedPath == URLComponents(url: first, resolvingAgainstBaseURL: false)?.percentEncodedPath,
              let query = parts.queryItems, query.count == 2,
              query.contains(.init(name: "$select", value: fields)),
              let page = query.first(where: { $0.name != "$select" }), let value = page.value else { return nil }
        switch page.name {
        case "$skiptoken" where (1...4_096).contains(value.utf8.count) && value.utf8.allSatisfy({ (33...126).contains($0) }): return url
        case "$skip" where UInt32(value).map({ $0 > 0 && String($0) == value }) == true: return url
        default: return nil
        }
    }

    func selectedBrowserAddress(for selection: Item, in folder: OneDriveFolderLocation) async throws -> URL {
        try await validate(folder)
        guard let wire = try await readItemMetadata(selection.id, in: folder, includingBrowserAddress: true),
              let current = Item(wire, drive: driveID, parent: parentID(in: folder)), current.id == selection.id,
              current.isFolder == selection.isFolder, current.name.utf8.elementsEqual(selection.name.utf8),
              let tag = selection.metadataTag, current.metadataTag == tag, !current.isPending else { throw OneDriveFailure.changed }
        guard let address = wire.webUrl, let checked = Self.browserAddress(address, itemID: current.id, driveKind: driveKind) else {
            throw OneDriveFailure.unverifiedBrowserAddress
        }
        try await validate(folder)
        return checked
    }

    func checkMediaDetails(of selection: Item, kind: OneDriveMediaDetails.Kind, in folder: OneDriveFolderLocation)
        async throws -> OneDriveMediaDetails {
        func matches(_ current: Item) -> Bool {
            current.id == selection.id && current.name.utf8.elementsEqual(selection.name.utf8)
                && current.size == selection.size && current.mediaKind == kind && !current.isPending
                && selection.metadataTag != nil && current.metadataTag == selection.metadataTag
        }
        try await validate(folder)
        guard isChildID(selection.id, in: folder) else { throw OneDriveFailure.changed }
        let fields = Self.selectedFields + (kind == .image ? ",image,photo" : ",\(kind.rawValue)")
        let selected: MediaReply = try await get(Self.url(itemPath(selection), fields: fields), limit: 64 << 10)
        guard let current = Item(selected.item, drive: driveID, parent: parentID(in: folder)), matches(current)
        else { throw OneDriveFailure.changed }
        try await validate(folder)
        guard matches(try await observeItem(selection.id, in: folder)) else { throw OneDriveFailure.changed }
        return selected.details(kind)
    }

    func checkChecksumSelection(_ selection: Item, in folder: OneDriveFolderLocation) async throws {
        try await validate(folder)
        let current = try await observeItem(selection.id, in: folder)
        guard selection.matchesVersion(current), !current.isPending else { throw OneDriveFailure.changed }
    }

    static func browserAddress(_ address: String, itemID: String, driveKind: OneDriveDriveKind) -> URL? {
        switch driveKind {
        case .personal:
            return personalBrowserAddress(address, itemID: itemID)
        case .business:
            guard (1...2_048).contains(address.utf8.count), !address.contains("\\"),
                  address.utf8.allSatisfy({ (33...126).contains($0) }),
                  let parts = URLComponents(string: address, encodingInvalidCharacters: false),
                  parts.scheme == "https", let host = parts.host?.lowercased(),
                  isSharePointHost(host), parts.port == nil, parts.user == nil, parts.password == nil,
                  parts.fragment == nil, !parts.path.isEmpty, parts.path.hasPrefix("/"),
                  !parts.path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { return nil }
            return parts.url
        }
    }

    static func isSharePointHost(_ host: String) -> Bool {
        host.hasSuffix(".sharepoint.com") || host.hasSuffix(".sharepoint.us")
            || host.hasSuffix(".sharepoint.de") || host.hasSuffix(".sharepoint.cn")
    }

    static func personalBrowserAddress(_ address: String, itemID: String) -> URL? {
        guard (1...2_048).contains(address.utf8.count), !address.contains("\\"),
              address.utf8.allSatisfy({ (33...126).contains($0) }),
              let parts = URLComponents(string: address, encodingInvalidCharacters: false),
              parts.scheme == "https", parts.host == "onedrive.live.com", parts.port == nil, parts.user == nil, parts.password == nil,
              parts.fragment == nil, parts.percentEncodedPath.isEmpty || parts.percentEncodedPath == "/",
              let query = parts.queryItems, (1...2).contains(query.count), Set(query.map(\.name)).count == query.count,
              query.allSatisfy({ ["id", "resid", "cid"].contains($0.name) }) else { return nil }
        let resource = query.filter { $0.name == "id" || $0.name == "resid" }
        guard resource.count == 1, let proved = resource.first, proved.value?.utf8.elementsEqual(itemID.utf8) == true else { return nil }
        if let drive = query.first(where: { $0.name == "cid" }) {
            guard let owner = itemID.split(separator: "!", maxSplits: 1).first, itemID.contains("!"),
                  let value = drive.value, value.utf8.elementsEqual(owner.utf8) else { return nil }
        }
        var clean = URLComponents()
        clean.scheme = "https"
        clean.host = "onedrive.live.com"
        clean.path = "/"
        clean.queryItems = query.sorted { $0.name < $1.name }
        return clean.url
    }

    func validateNewItemSlot(_ name: String, in folder: OneDriveFolderLocation,
                             matchingRevision: OneDriveFolderRevision? = nil) async throws {
        guard allowsChanges, OneDrivePublicationIntent.supports(folder),
              try await validate(folder, matchingRevision: matchingRevision) else { throw OneDriveFailure.changesUnavailable }
        guard case .vacant = try await checkName(name, in: folder) else { throw OneDriveFailure.nameInUse }
        guard try await validate(folder, matchingRevision: matchingRevision) else { throw OneDriveFailure.changesUnavailable }
    }

    func checkRename(_ intent: OneDrivePublicationIntent, in folder: OneDriveFolderLocation) async throws {
        guard let rename = intent.rename, allowsChanges, intent.account == account, intent.matches(folder),
              OneDrivePublicationIntent.supports(folder), try await validate(folder) else {
            throw OneDriveFailure.changesUnavailable
        }
        guard case .item(let fromName) = try await checkName(rename.originalName, in: folder),
              fromName.matchesOriginalRevision(rename) else { throw OneDriveFailure.changed }
        guard case .vacant = try await checkName(intent.name, in: folder) else { throw OneDriveFailure.nameInUse }
        guard try await validate(folder),
              try await observeItem(rename.itemID, in: folder, observingFolder: rename.isFolder).matchesOriginalRevision(rename)
        else { throw OneDriveFailure.changed }
    }

    func submitRename(_ intent: OneDrivePublicationIntent, in folder: OneDriveFolderLocation) async throws -> RenameReply {
        guard let rename = intent.rename, allowsChanges, intent.account == account, intent.matches(folder),
              Self.validID(rename.itemID), isChildID(rename.itemID, in: folder) else { throw OneDriveFailure.changesUnavailable }
        let endpoint = Self.url("/v1.0/drives/\(driveID)/items/\(rename.itemID)")
        var request = try Self.graphRequest(endpoint, bearer: bearer, expires: expires)
        request.httpMethod = "PATCH"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(rename.itemTag, forHTTPHeaderField: "If-Match")
        request.httpBody = try JSONEncoder().encode(["name": intent.name])
        try Task.checkCancellation()
        let limit = 64 << 10
        let reply = try await send(request, limit)
        guard reply.body.count <= limit else { throw OneDriveFailure.responseLimit }
        if reply.status == 412 { return .sourceChanged }
        if Self.isNameConflict(reply) { return .occupied }
        guard reply.status == 200 else { throw OneDriveFailure.apiStatus(reply.status) }
        guard let wire = try? JSONDecoder().decode(ItemReply.self, from: reply.body),
              let accepted = Item(wire, drive: driveID, parent: parentID(in: folder)), accepted.isFolder == rename.isFolder,
              accepted.id == rename.itemID, accepted.name.utf8.elementsEqual(intent.name.utf8)
        else { throw OneDriveFailure.changed }
        return .accepted
    }

    func renameState(_ intent: OneDrivePublicationIntent, in folder: OneDriveFolderLocation, requiringCollision: Bool = false)
        async throws -> OneDrivePublicationState {
        guard let rename = intent.rename, intent.account == account, intent.matches(folder) else { throw OneDriveFailure.changed }
        guard try await validate(folder) else { return .renameUncertain }
        let old = try await checkName(rename.originalName, in: folder)
        let new = try await checkName(intent.name, in: folder)
        let source = try await observeItem(rename.itemID, in: folder, observingFolder: rename.isFolder)
        guard try await validate(folder) else { return .renameUncertain }
        if case .item(let before) = old, source.matchesRenameObservation(before), source.matchesOriginalRevision(rename) {
            let original: OneDrivePublicationState = rename.isFolder ? .originalFolderVisible : .originalFileVisible
            if case .vacant = new, !requiringCollision { return original }
            if case .item(let occupied) = new, occupied.id != rename.itemID { return original }
        }
        if !requiringCollision, case .vacant = old, case .item(let after) = new, source.matchesRenameObservation(after),
           source.name.utf8.elementsEqual(intent.name.utf8), source.matchesRenamedRevision(rename) {
            return rename.isFolder ? .renamedFolderVisible : .renamedFileVisible
        }
        return .renameUncertain
    }

    func checkMove(_ intent: OneDrivePublicationIntent, in folder: OneDriveFolderLocation) async throws {
        let origin = intent.location(in: folder.connectionID)
        guard let move = intent.move, allowsChanges, intent.account == account,
              intent.moveDestination(in: folder.connectionID) == folder,
              OneDrivePublicationIntent.supportsMove(from: origin, to: folder),
              try await validate(origin), try await validate(folder) else { throw OneDriveFailure.changesUnavailable }
        guard case .item(let named) = try await checkName(intent.name, in: origin), named.matchesOriginalRevision(move.source)
        else { throw OneDriveFailure.changed }
        guard case .vacant = try await checkName(intent.name, in: folder) else { throw OneDriveFailure.nameInUse }
        let movingFolder = move.source.isFolder
        guard try await reportsNoSharing(for: move.source.itemID, requiringOwner: movingFolder),
              try await reportsNoSharing(for: parentID(in: folder), requiringOwner: movingFolder)
        else { throw OneDriveFailure.changesUnavailable }
        if movingFolder {
            guard try await reportsNoSharing(for: parentID(in: origin), requiringOwner: true) else {
                throw OneDriveFailure.changesUnavailable
            }
        }
        guard try await validate(origin), try await validate(folder) else { throw OneDriveFailure.changesUnavailable }
        guard try await confirmsMoveRevision(of: named, in: origin) else {
            throw OneDriveFailure.changed
        }
    }

    func submitMove(_ intent: OneDrivePublicationIntent, in folder: OneDriveFolderLocation) async throws -> RenameReply {
        let origin = intent.location(in: folder.connectionID)
        guard let move = intent.move, allowsChanges, intent.account == account, move.source.isValid,
              intent.moveDestination(in: folder.connectionID) == folder,
              parentID(in: origin) != parentID(in: folder), isChildID(move.source.itemID, in: origin),
              isChildID(move.source.itemID, in: folder) else { throw OneDriveFailure.changesUnavailable }
        let endpoint = Self.url("/v1.0/drives/\(driveID)/items/\(move.source.itemID)")
        var request = try Self.graphRequest(endpoint, bearer: bearer, expires: expires)
        request.httpMethod = "PATCH"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(move.source.itemTag, forHTTPHeaderField: "If-Match")
        request.httpBody = try JSONEncoder().encode(MoveArgument(parentReference: .init(id: parentID(in: folder))))
        guard Self.isMoveRequest(request) else { throw OneDriveFailure.invalidConfiguration }
        try Task.checkCancellation()
        let limit = 64 << 10
        let reply = try await send(request, limit)
        guard reply.body.count <= limit else { throw OneDriveFailure.responseLimit }
        if reply.status == 412 { return .sourceChanged }
        if Self.isNameConflict(reply) { return .occupied }
        guard reply.status == 200 else { throw OneDriveFailure.apiStatus(reply.status) }
        guard let wire = try? JSONDecoder().decode(ItemReply.self, from: reply.body),
              let accepted = Item(wire, drive: driveID, parent: parentID(in: folder)), accepted.isFolder == move.source.isFolder,
              accepted.id == move.source.itemID, accepted.name.utf8.elementsEqual(intent.name.utf8) else {
            throw OneDriveFailure.changed
        }
        return .accepted
    }

    func reportsNoSharing(for itemID: String, requiringOwner: Bool = false) async throws -> Bool {
        guard Self.validID(itemID) else { return false }
        let path = "/v1.0/drives/\(driveID)/items/\(itemID)/permissions"
        let permissions: Collection<PermissionEntry> = try await get(Self.url(path, fields: "id,roles,inheritedFrom"), limit: 32 << 10)
        guard permissions.continuation == nil, permissions.value.count <= 1,
              !requiringOwner || permissions.value.count == 1 else { return false }
        return permissions.value.allSatisfy { (1...256).contains($0.id.utf8.count) && $0.roles == ["owner"] && $0.inheritedFrom == nil }
    }

    func confirmsMoveRevision(of item: Item, in folder: OneDriveFolderLocation) async throws -> Bool {
        guard let revision = item.renameRevision else { return false }
        if item.isFolder {
            guard item.isEmptyMoveFolder else { return false }
            struct Child: Decodable { let id: String }
            let path = "/v1.0/drives/\(driveID)/items/\(item.id)/children"
            let children: Collection<Child> = try await get(Self.url(path, fields: "id", limit: 1), limit: 8 << 10)
            guard children.value.isEmpty, children.continuation == nil else { return false }
        }
        let confirmed = try await observeItem(item.id, in: folder, observingFolder: item.isFolder)
        return confirmed.matchesOriginalRevision(revision) && (!item.isFolder || confirmed.isEmptyMoveFolder)
    }

    func moveState(_ intent: OneDrivePublicationIntent, in folder: OneDriveFolderLocation, requiringCollision: Bool = false)
        async throws -> OneDrivePublicationState {
        let origin = intent.location(in: folder.connectionID)
        guard let move = intent.move, intent.account == account, intent.moveDestination(in: folder.connectionID) == folder,
              try await validate(origin), try await validate(folder) else { return .moveUnconfirmed }
        let old = try await checkName(intent.name, in: origin)
        let new = try await checkName(intent.name, in: folder)
        if case .item(let before) = old, before.matchesOriginalRevision(move.source) {
            guard try await confirmsMoveRevision(of: before, in: origin), try await validate(origin), try await validate(folder)
            else { return .moveUnconfirmed }
            if case .vacant = new, !requiringCollision { return .moveSourceVisible }
            if case .item(let occupied) = new, occupied.id != before.id { return .moveSourceVisible }
        }
        let movingFolder = move.source.isFolder
        if !requiringCollision, case .vacant = old, case .item(let after) = new, after.name.utf8.elementsEqual(intent.name.utf8),
           after.matchesRenamedRevision(move.source), try await reportsNoSharing(for: after.id, requiringOwner: movingFolder),
           try await reportsNoSharing(for: parentID(in: folder), requiringOwner: movingFolder),
           try await validate(origin), try await validate(folder), try await confirmsMoveRevision(of: after, in: folder) {
            if movingFolder {
                guard case .vacant = try await checkName(intent.name, in: origin) else { return .moveUnconfirmed }
            }
            return move.visibleState
        }
        return .moveUnconfirmed
    }

    func checkTrash(_ intent: OneDrivePublicationIntent, in folder: OneDriveFolderLocation,
                    checkingCheckout: Bool = false) async throws {
        guard let original = intent.trash, allowsChanges, intent.account == account, intent.matches(folder),
              OneDrivePublicationIntent.supports(folder), try await validate(folder) else { throw OneDriveFailure.changesUnavailable }
        guard case .item(let byName) = try await checkName(original.originalName, in: folder), byName.matchesOriginalRevision(original),
              try await validate(folder) else { throw OneDriveFailure.changed }
        let byID = try await observeItem(original.itemID, in: folder, observingFolder: original.isFolder,
            includingPublication: checkingCheckout)
        guard byID.matchesOriginalRevision(original) else { throw OneDriveFailure.changed }
        if checkingCheckout, byID.publication == .checkedOut { throw OneDriveFailure.checkedOut }
    }

    func submitTrash(_ intent: OneDrivePublicationIntent, in folder: OneDriveFolderLocation) async throws -> Bool {
        guard let original = intent.trash, allowsChanges, intent.account == account, intent.matches(folder),
              Self.validID(original.itemID), isChildID(original.itemID, in: folder) else { throw OneDriveFailure.changesUnavailable }
        let endpoint = Self.url("/v1.0/drives/\(driveID)/items/\(original.itemID)")
        var request = try Self.graphRequest(endpoint, bearer: bearer, expires: expires)
        request.httpMethod = "DELETE"
        request.setValue(original.itemTag, forHTTPHeaderField: "If-Match")
        guard Self.isTrashRequest(request) else { throw OneDriveFailure.invalidConfiguration }
        try Task.checkCancellation()
        let reply = try await send(request, 0)
        if reply.status == 412 { return false }
        guard reply.status == 204, reply.body.isEmpty else { throw OneDriveFailure.apiStatus(reply.status) }
        return true
    }

    func trashState(_ intent: OneDrivePublicationIntent, in folder: OneDriveFolderLocation) async throws -> OneDrivePublicationState {
        guard let original = intent.trash, intent.account == account, intent.matches(folder),
              try await validate(folder) else { return .trashUnconfirmed }
        let wire = try await readItemMetadata(original.itemID, in: folder)
        let identified = wire.flatMap { Item($0, drive: driveID, parent: parentID(in: folder)) }
        if wire != nil, identified?.id != original.itemID || identified?.isFolder != original.isFolder {
            return .trashUnconfirmed
        }
        let named = try await checkName(original.originalName, in: folder)
        guard try await validate(folder) else { return .trashUnconfirmed }
        if let identified, case .item(let byName) = named, identified.matchesOriginalRevision(original),
           identified.matchesRenameObservation(byName) {
            return original.isFolder ? .originalFolderVisible : .originalFileVisible
        }
        if identified == nil {
            if case .vacant = named { return .trashSourceAbsent }
            if case .item(let occupant) = named, occupant.id != original.itemID { return .trashSourceAbsent }
        }
        return .trashUnconfirmed
    }

    func reviewTrashState(_ intent: OneDrivePublicationIntent, in folder: OneDriveFolderLocation) async throws
        -> OneDrivePublicationState {
        let state = try await trashState(intent, in: folder)
        guard state == .trashSourceAbsent, let original = intent.trash, Self.validID(original.itemID),
              isChildID(original.itemID, in: folder) else { return state }
        guard let record = try await readItemMetadata(original.itemID, in: folder, includingDeletedItem: true)
        else { return .trashSourceAbsent }
        // The provider can omit descriptive metadata from a deleted item. Any
        // metadata it does return must still agree with the checked selection.
        guard record.id == original.itemID, record.deleted != nil, record.root == nil,
              original.isFolder ? record.file == nil : record.folder == nil,
              record.package == nil, record.remoteItem == nil,
              record.name.map({ $0.utf8.elementsEqual(original.originalName.utf8) }) ?? true,
              record.parentReference?.id.map({ $0 == parentID(in: folder) }) ?? true,
              record.parentReference?.driveId.map({ Self.matchesDriveID($0, driveID) }) ?? true,
              record.parentReference?.driveType.map({ $0 == driveKind.rawValue }) ?? true,
              try await validate(folder) else { return .trashUnconfirmed }
        return .trashReportedDeleted
    }

    func observeItem(_ id: String, in folder: OneDriveFolderLocation, observingFolder: Bool = false,
                             includingPublication: Bool = false) async throws -> Item {
        guard let wire = try await readItemMetadata(id, in: folder, includingPublication: includingPublication),
              let item = Item(wire, drive: driveID, parent: parentID(in: folder)), item.id == id, item.isFolder == observingFolder
        else { throw OneDriveFailure.changed }
        return item
    }

    func readItemMetadata(_ id: String, in folder: OneDriveFolderLocation, includingDeletedItem: Bool = false,
                                  includingBrowserAddress: Bool = false, includingPublication: Bool = false)
        async throws -> ItemReply? {
        guard Self.validID(id), isChildID(id, in: folder) else { throw OneDriveFailure.changed }
        let fields = if includingDeletedItem { Self.deletedItemFields }
            else { Self.selectedFields + (includingBrowserAddress ? ",webUrl" : "") + (includingPublication ? ",publication" : "") }
        let route = Self.url("/v1.0/drives/\(driveID)/items/\(id)", fields: fields, includingDeletedItem: includingDeletedItem)
        let limit = includingDeletedItem ? 16 << 10 : 64 << 10
        var request = try Self.graphRequest(route, bearer: bearer, expires: expires)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let reply = try await send(request, limit)
        try Task.checkCancellation()
        if reply.status == 404 { return nil }
        return try Self.decode(reply, limit: limit)
    }

    func submitFolder(_ intent: OneDrivePublicationIntent, in parent: OneDriveFolderLocation) async throws -> PublicationReply {
        guard allowsChanges, intent.account == account, intent.upload == nil, intent.rename == nil, intent.trash == nil, intent.move == nil,
              intent.matches(parent), OneDrivePublicationIntent.validName(intent.name) else {
            throw OneDriveFailure.changesUnavailable
        }
        let parentID = parentID(in: parent)
        var request = try Self.graphRequest(Self.url("/v1.0/drives/\(driveID)/items/\(parentID)/children"), bearer: bearer, expires: expires)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONEncoder().encode(CreateFolderArgument(name: intent.name))
        let limit = 64 << 10
        let result = try await send(request, limit)
        guard result.body.count <= limit else { throw OneDriveFailure.responseLimit }
        if result.status == 409, (try? JSONDecoder().decode(ErrorReply.self, from: result.body))?.error.code == "nameAlreadyExists" {
            return .occupied
        }
        guard result.status == 201 else { throw OneDriveFailure.apiStatus(result.status) }
        guard let wire = try? JSONDecoder().decode(ItemReply.self, from: result.body), let folder = Item(wire, drive: driveID, parent: parentID),
              folder.isFolder, isChildID(folder.id, in: parent), folder.name.utf8.elementsEqual(intent.name.utf8)
        else { throw OneDriveFailure.changed }
        return .accepted(folder)
    }

    func submitEmptyText(_ intent: OneDrivePublicationIntent, in folder: OneDriveFolderLocation) async throws -> PublicationReply {
        guard allowsChanges, intent.isEmptyTextFile || intent.upload == .emptyText, intent.upload == .emptyText,
              intent.account == account, intent.matches(folder), OneDrivePublicationIntent.validName(intent.name)
        else { throw OneDriveFailure.changesUnavailable }
        let parent = parentID(in: folder)
        let path = "/v1.0/drives/\(driveID)/items/\(parent):/\(intent.name):/content"
        var components = URLComponents(url: Self.url(path), resolvingAgainstBaseURL: false)!
        components.queryItems = [Self.refuseNameConflict]
        guard let url = components.url else { throw OneDriveFailure.invalidConfiguration }
        var request = try Self.graphRequest(url, bearer: bearer, expires: expires)
        request.httpMethod = "PUT"
        request.setValue("text/plain", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("*", forHTTPHeaderField: "If-None-Match")
        request.httpBody = Data()
        guard Self.isCreateEmptyTextRequest(request) else { throw OneDriveFailure.invalidConfiguration }
        let limit = 64 << 10
        let reply = try await send(request, limit)
        guard reply.body.count <= limit else { throw OneDriveFailure.responseLimit }
        if Self.isNameConflict(reply) || reply.status == 412 { return .occupied }
        guard reply.status == 201 || reply.status == 200 else { throw OneDriveFailure.apiStatus(reply.status) }
        guard let wire = try? JSONDecoder().decode(ItemReply.self, from: reply.body),
              let file = Item(wire, drive: driveID, parent: parent), !file.isFolder, !file.isSharedOrPending,
              isChildID(file.id, in: folder), file.name.utf8.elementsEqual(intent.name.utf8), file.size == 0
        else { throw OneDriveFailure.changed }
        return .accepted(file)
    }

    func beginNewUpload(_ intent: OneDrivePublicationIntent, in folder: OneDriveFolderLocation) async throws -> UploadAddress {
        guard allowsChanges, intent.account == account, intent.matches(folder), let upload = intent.upload,
              intent.isStagedUpload ? upload.isValidStaged : upload.isValid,
              OneDrivePublicationIntent.validName(intent.name) else { throw OneDriveFailure.changesUnavailable }
        let route = "/v1.0/drives/\(driveID)/items/\(parentID(in: folder)):/\(intent.name):/createUploadSession"
        var request = try Self.graphRequest(Self.url(route), bearer: bearer, expires: expires)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        request.httpBody = try encoder.encode(CreateUploadArgument(item: .init(name: intent.name)))
        let limit = 32 << 10
        let response = try await send(request, limit)
        guard response.body.count <= limit else { throw OneDriveFailure.responseLimit }
        if Self.isNameConflict(response) { throw OneDriveFailure.nameInUse }
        guard response.status == 200 else {
            let code = (try? JSONDecoder().decode(ErrorReply.self, from: response.body))?.error.code ?? "none"
            Self.graphLog.notice("OneDrive createUploadSession failed: status=\(response.status) code=\(code, privacy: .public)")
            throw OneDriveFailure.apiStatus(response.status)
        }
        guard let reply = try? JSONDecoder().decode(UploadSessionReply.self, from: response.body),
              reply.nextExpectedRanges.map({ ranges in
                  ranges == ["0-"] || ranges == ["0-\(max(0, upload.length - 1))"] || (ranges.count == 1 && ranges[0].hasPrefix("0-"))
              }) ?? true,
              reply.uploadUrl.utf8.count <= 8_192, let address = URL(string: reply.uploadUrl),
              address.absoluteString == reply.uploadUrl, Self.isUploadAddress(address),
              let expiration = Self.uploadExpiration(reply.expirationDateTime) else {
            Self.graphLog.notice("OneDrive upload address rejected")
            throw OneDriveFailure.unverifiedUploadAddress
        }
        try Task.checkCancellation()
        return .init(url: address, expiration: expiration)
    }

    func cancelUploadSession(_ address: UploadAddress) async {
        guard Self.isSharePointUploadHost(address.url), Self.isUploadAddress(address.url) else { return }
        var request = URLRequest(url: address.url)
        request.httpMethod = "DELETE"
        _ = try? await send(request, 8 << 10)
    }

    static func isCancelUploadSessionRequest(_ request: URLRequest) -> Bool {
        guard request.httpMethod == "DELETE", let url = request.url, isUploadAddress(url),
              request.httpBody == nil, request.value(forHTTPHeaderField: "Authorization") == nil,
              request.value(forHTTPHeaderField: "Cookie") == nil else { return false }
        return true
    }

    func submitUpload(_ bytes: Data, with intent: OneDrivePublicationIntent, at address: UploadAddress,
                      in folder: OneDriveFolderLocation) async throws -> PublicationReply {
        guard allowsChanges, intent.account == account, intent.matches(folder), let upload = intent.upload, upload.length == bytes.count,
              upload.isValid, address.expiration > Date(), Self.isUploadAddress(address.url) else {
            throw OneDriveFailure.unverifiedUploadAddress
        }
        try Task.checkCancellation()
        let request = Self.uploadRequest(bytes, offset: 0, total: upload.length, address: address.url)
        let limit = 64 << 10
        let response = try await send(request, limit)
        guard response.body.count <= limit else { throw OneDriveFailure.responseLimit }
        if Self.isNameConflict(response) { return .occupied }
        guard response.status == 201 || response.status == 200 else { throw OneDriveFailure.apiStatus(response.status) }
        guard let wire = try? JSONDecoder().decode(ItemReply.self, from: response.body),
              let file = Item(wire, drive: driveID, parent: parentID(in: folder), allowMissingParentReference: true),
              isChildID(file.id, in: folder), !file.isFolder,
              file.name.utf8.elementsEqual(intent.name.utf8), file.size == Int64(upload.length) else { throw OneDriveFailure.changed }
        return .accepted(file)
    }

    func stagedUploadRequest(_ bytes: Data, offset: Int, with intent: OneDrivePublicationIntent, at address: UploadAddress,
        in folder: OneDriveFolderLocation) throws -> URLRequest {
        guard allowsChanges, intent.account == account, intent.matches(folder), intent.isStagedUpload,
              let upload = intent.upload, upload.isValidStaged, (0..<upload.length).contains(offset),
              offset.isMultiple(of: Self.uploadPartBytes), bytes.count == min(Self.uploadPartBytes, upload.length - offset),
              address.expiration > Date(), Self.isUploadAddress(address.url) else { throw OneDriveFailure.unverifiedUploadAddress }
        let request = Self.uploadRequest(bytes, offset: offset, total: upload.length, address: address.url)
        guard Self.uploadStatuses(for: request) != nil else { throw OneDriveFailure.invalidConfiguration }
        return request
    }

    static func uploadRequest(_ bytes: Data, offset: Int, total: Int, address: URL) -> URLRequest {
        var request = URLRequest(url: address)
        request.httpMethod = "PUT"
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(String(bytes.count), forHTTPHeaderField: "Content-Length")
        request.setValue(uploadRange(offset: offset, count: bytes.count, total: total), forHTTPHeaderField: "Content-Range")
        request.httpBody = bytes
        return request
    }

    static func uploadRange(offset: Int, count: Int, total: Int) -> String {
        "bytes \(offset)-\(offset + count - 1)/\(total)"
    }

    static func uploadStatuses(for request: URLRequest) -> Set<Int>? {
        guard let url = request.url, isUploadAddress(url), request.httpMethod == "PUT", let body = request.httpBody,
              (1...uploadPartBytes).contains(body.count), request.value(forHTTPHeaderField: "Authorization") == nil,
              request.value(forHTTPHeaderField: "Cookie") == nil,
              request.value(forHTTPHeaderField: "Content-Length") == String(body.count),
              let range = request.value(forHTTPHeaderField: "Content-Range"), range.utf8.count <= 80,
              range.hasPrefix("bytes ") else { return nil }
        let fields = range.dropFirst(6).split(whereSeparator: { $0 == "-" || $0 == "/" })
        guard fields.count == 3, let offset = Int(fields[0]), let total = Int(fields[2]),
              (1...OneDriveUploadSelection.maximumSingleFileBytes).contains(total), (0..<total).contains(offset),
              body.count <= total - offset, range == uploadRange(offset: offset, count: body.count, total: total)
        else { return nil }
        if total <= OneDriveUploadSelection.maximumBytes {
            return offset == 0 && body.count == total ? [200, 201, 409] : nil
        }
        guard offset.isMultiple(of: uploadPartBytes), body.count == min(uploadPartBytes, total - offset) else { return nil }
        return offset + body.count == total ? [200, 201, 409] : [202, 409]
    }

    func sendStagedUploadPart(_ request: URLRequest, end: Int, with intent: OneDrivePublicationIntent,
        at address: UploadAddress, in folder: OneDriveFolderLocation) async throws -> StagedUploadReply {
        guard let upload = intent.upload, request.url == address.url, address.expiration > Date() else {
            throw OneDriveFailure.unverifiedUploadAddress
        }
        try Task.checkCancellation()
        let limit = 64 << 10
        let response = try await send(request, limit)
        guard response.body.count <= limit else { throw OneDriveFailure.responseLimit }
        if Self.isNameConflict(response) { return .occupied }
        if end < upload.length {
            guard response.status == 202,
                  let reply = try? JSONDecoder().decode(UploadProgressReply.self, from: response.body),
                  let expiration = Self.uploadExpiration(reply.expirationDateTime),
                  reply.nextExpectedRanges == ["\(end)-"] || reply.nextExpectedRanges == ["\(end)-\(upload.length - 1)"]
                      || (reply.nextExpectedRanges.count == 1 && reply.nextExpectedRanges[0].hasPrefix("\(end)-"))
            else { throw OneDriveFailure.unexpectedReply }
            return .progress(.init(url: address.url, expiration: expiration))
        }
        // SharePoint-backed OneDrive (including my.microsoftpersonalcontent.com) may return 200 or 201 on final chunk.
        guard response.status == 201 || response.status == 200 else { throw OneDriveFailure.apiStatus(response.status) }
        guard let wire = try? JSONDecoder().decode(ItemReply.self, from: response.body), let id = wire.id,
              Self.validID(id), isChildID(id, in: folder), wire.name?.utf8.elementsEqual(intent.name.utf8) == true,
              wire.size == Int64(upload.length), wire.file != nil, wire.folder == nil, wire.remoteItem == nil,
              wire.root == nil, wire.package == nil, wire.deleted == nil,
              wire.parentReference.map({ $0.id == parentID(in: folder) && Self.matchesDriveID($0.driveId, driveID) }) != false
        else { throw OneDriveFailure.changed }
        return .accepted(id)
    }

    func verifyNewFile(_ accepted: Item, with intent: OneDrivePublicationIntent, bytes: Data, in folder: OneDriveFolderLocation)
        async throws -> Bool {
        try await verifiedNewFile(accepted, with: intent, bytes: bytes, in: folder) != nil
    }

    func verifiedNewFile(_ accepted: Item, with intent: OneDrivePublicationIntent, bytes: Data, in folder: OneDriveFolderLocation)
        async throws -> Item? {
        guard let upload = intent.upload, case .item(let byName) = try await checkName(intent.name, in: folder),
              byName.id == accepted.id, byName.name.utf8.elementsEqual(accepted.name.utf8), !byName.isFolder,
              byName.witness?.matches(upload) == true else { return nil }
        guard try await read(byName, in: folder, atMost: OneDriveUploadSelection.maximumBytes) == bytes,
              case .item(let again) = try await checkName(intent.name, in: folder), byName.matchesVersion(again),
              try await validate(folder) else { return nil }
        return again
    }

    func replacementFileMatches(_ revision: OneDriveItemRevision, contents: OneDriveUploadFingerprint,
                                in folder: OneDriveFolderLocation) async throws -> Bool {
        try await replacementFileContents(revision, contents: contents, in: folder) != nil
    }

    func replacementFileContents(_ revision: OneDriveItemRevision, contents: OneDriveUploadFingerprint,
                                  in folder: OneDriveFolderLocation) async throws -> Data? {
        guard try await validate(folder),
              case .item(let named) = try await checkName(revision.originalName, in: folder),
              named.matchesOriginalRevision(revision), named.witness?.matches(contents) == true else { return nil }
        let body = try await read(named, in: folder, atMost: OneDriveSession.maximumTextBytes, requiringUnshared: true)
        guard try OneDriveUploadFingerprint(body) == contents,
              case .item(let current) = try await checkName(revision.originalName, in: folder),
              current.matchesOriginalRevision(revision), try await validate(folder) else { return nil }
        return body
    }

    func draftReplacementState(_ intent: OneDrivePublicationIntent, in folder: OneDriveFolderLocation)
        async throws -> OneDrivePublicationState {
        guard let replacement = intent.draftReplacement, intent.account == account, intent.matches(folder),
              try await validate(folder) else { return .draftReplacementUnconfirmed }
        let savedDraft = try await replacementFileMatches(replacement.prepared, contents: replacement.editedContents, in: folder)
        switch try await checkName(intent.name, in: folder) {
        case .vacant:
            return savedDraft ? .editedDraftVisible : .draftReplacementUnconfirmed
        case .other:
            return savedDraft ? .draftReplacementNameOccupied : .draftReplacementUnconfirmed
        case .item(let item):
            if item.id == replacement.original.itemID {
                return if savedDraft, try await replacementFileMatches(replacement.original,
                    contents: replacement.originalContents, in: folder) { .originalAndDraftVisible }
                else { .draftReplacementUnconfirmed }
            }
            if item.id != replacement.prepared.itemID, let current = item.renameRevision,
               try await replacementFileMatches(current, contents: replacement.editedContents, in: folder) {
                return .replacementContentsVisible
            }
            return savedDraft ? .draftReplacementNameOccupied : .draftReplacementUnconfirmed
        }
    }

    func verifyNewFolder(_ accepted: Item, in folder: OneDriveFolderLocation) async throws -> Bool {
        guard case .item(let byName) = try await checkName(accepted.name, in: folder), byName.isFolder, byName.id == accepted.id,
              byName.name.utf8.elementsEqual(accepted.name.utf8) else { return false }
        let url = Self.url("/v1.0/drives/\(driveID)/items/\(accepted.id)/children", fields: "id", limit: 1)
        let empty: Collection<ItemReply> = try await get(url, limit: 16 << 10)
        guard empty.value.isEmpty, empty.continuation == nil else { return false }
        let byIDURL = Self.url("/v1.0/drives/\(driveID)/items/\(accepted.id)", fields: Self.selectedFields)
        let live: ItemReply = try await get(byIDURL, limit: 64 << 10)
        guard let checked = Item(live, drive: driveID, parent: parentID(in: folder)), checked.isFolder, checked.id == accepted.id,
              checked.name.utf8.elementsEqual(accepted.name.utf8) else { return false }
        return try await validate(folder)
    }

    func publicationState(_ intent: OneDrivePublicationIntent, in folder: OneDriveFolderLocation,
                          compareBytes: Bool = true, receiving receive: Stream? = nil, expectedID: String? = nil,
                          confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> OneDrivePublicationState {
        if intent.draftReplacement != nil { return try await draftReplacementState(intent, in: folder) }
        if intent.trash != nil { return try await reviewTrashState(intent, in: folder) }
        if intent.versionRestore != nil { return try await versionRestoreState(intent, in: folder) }
        if intent.rename != nil { return try await renameState(intent, in: folder) }
        if let target = intent.moveDestination(in: folder.connectionID) { return try await moveState(intent, in: target) }
        guard intent.account == account, intent.matches(folder) else { throw OneDriveFailure.changed }
        try await validate(folder)
        let found = try await checkName(intent.name, in: folder)
        try await validate(folder)
        switch found {
        case .vacant: return .nameVacant
        case .item(let item):
            guard item.name.utf8.elementsEqual(intent.name.utf8) else { return .differentItemVisible }
            guard let upload = intent.upload else { return item.isFolder ? .folderVisible : .differentItemVisible }
            if intent.isStagedUpload {
                guard compareBytes, let receive, !item.isFolder, !item.isSharedOrPending, expectedID.map({ item.id == $0 }) != false,
                      (item.witness ?? item.stagedWitness)?.matches(upload) == true else { return .differentItemVisible }
                return try await verifyStagedFile(item, matches: upload, in: folder, receiving: receive, confirming: current)
                    ? .matchingFileVisible : .differentItemVisible
            }
            guard compareBytes, !item.isFolder, item.witness?.matches(upload) == true else { return .differentItemVisible }
            let contents = try await read(item, in: folder, atMost: OneDriveUploadSelection.maximumBytes)
            guard Data(SHA256.hash(data: contents)) == upload.sha256,
                  case .item(let again) = try await checkName(intent.name, in: folder), item.matchesVersion(again)
            else { return .differentItemVisible }
            try await validate(folder)
            return .matchingFileVisible
        case .other: return .differentItemVisible
        }
    }

    func verifyStagedFile(_ file: Item, matches upload: OneDriveUploadFingerprint, in folder: OneDriveFolderLocation,
        receiving receive: Stream, confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> Bool {
        guard try await validate(folder) else { return false }
        let digest = ProviderStreamDigest(length: upload.length, changed: OneDriveFailure.changed)
        let usesStagedWitness = file.stagedWitness != nil
        try await receiveCheckedFile(file, in: folder, stagedDownload: usesStagedWitness, receiving: receive,
            confirming: current, progress: nil) { try await digest.append($0, at: $1) }
        guard try await digest.digest() == upload.sha256,
              case .item(let again) = try await checkName(file.name, in: folder), !again.isSharedOrPending,
              file.matchesVersion(again, forStagedDownload: usesStagedWitness), try await validate(folder), await current()
        else { return false }
        return true
    }

    func checkName(_ name: String, in folder: OneDriveFolderLocation) async throws -> FolderSlot {
        guard OneDrivePublicationIntent.validName(name) else { throw OneDriveFailure.changed }
        let parentID = parentID(in: folder)
        let route = folder.isRoot ? "root" : "items/\(parentID)"
        let url = Self.url("/v1.0/drives/\(driveID)/\(route):/\(name)", fields: Self.selectedFields)
        var request = try Self.graphRequest(url, bearer: bearer, expires: expires)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let limit = 64 << 10
        let reply = try await send(request, limit)
        if reply.status == 404 { return .vacant }
        guard reply.status == 200 else { throw OneDriveFailure.apiStatus(reply.status) }
        guard reply.body.count <= limit, let wire = try? JSONDecoder().decode(ItemReply.self, from: reply.body),
              let id = wire.id, Self.validID(id), isChildID(id, in: folder), let spelling = wire.name,
              OneDrivePublicationIntent.matches(name, spelling), Self.matchesDriveID(wire.parentReference?.driveId, driveID),
              wire.parentReference?.id == parentID else { throw OneDriveFailure.changed }
        if let item = Item(wire, drive: driveID, parent: parentID) { return .item(item) }
        return .other
    }

    func parentID(in folder: OneDriveFolderLocation) -> String { folder.segments.last?.id ?? rootID }

    func isChildID(_ id: String, in folder: OneDriveFolderLocation) -> Bool {
        id != rootID && !folder.segments.contains { $0.id == id }
    }

    static func isNameConflict(_ reply: BoundedProviderHTTPS.Reply) -> Bool {
        reply.status == 409 && (try? JSONDecoder().decode(ErrorReply.self, from: reply.body))?.error.code == "nameAlreadyExists"
    }

    static func parseDate(_ value: String) -> Date? {
        guard value.utf8.count <= 64 else { return nil }
        return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(value))
            ?? (try? Date.ISO8601FormatStyle().parse(value))
    }

    static func uploadExpiration(_ value: String) -> Date? {
        guard let date = parseDate(value), date > Date(), date.timeIntervalSinceNow <= 7 * 24 * 3600 else { return nil }
        return date
    }
}

struct OneDriveGraph: Sendable {
    typealias Transport = @Sendable (URLRequest, Int) async throws -> BoundedProviderHTTPS.Reply
    typealias Stream = @Sendable (URLRequest, Int, @Sendable (BoundedProviderHTTPS.Reply) throws -> Void,
                                  @Sendable (Data, Int) async throws -> Void) async throws -> Void
    static let graphLog = Logger(subsystem: "com.respawnstudios.traverse", category: "OneDriveGraph")
    static let selectedFields = "id,name,folder,file,remoteItem,package,deleted,root,parentReference,size,lastModifiedDateTime,eTag,cTag,shared,pendingOperations"
    static let deletedItemFields = "id,name,deleted,parentReference,folder,remoteItem,package,root"
    static let pageSize = 100
    static let maximumPages = 6
    static let maximumDepth = 12

    let send: Transport
    let bearer: String
    let expires: ContinuousClock.Instant
    let driveID: String
    let rootID: String
    let driveKind: OneDriveDriveKind
    let allowsChanges: Bool
    let accountDisplayName: String?
    let storageAtSignIn: OneDriveStorageStatus?
    var account: Data {
        let prefix = driveKind == .business ? "OneDrive Business" : "OneDrive Personal"
        return Data(SHA256.hash(data: Data("\(prefix)\n\(driveID)\n\(rootID)".utf8)))
    }

    struct TokenReply: Decodable {
        let access_token: String
        let token_type: String
        let expires_in: Int
        let scope: String
        let refresh_token: String?
        let id_token: String?
    }

    struct Drive: Decodable {
        struct Owner: Decodable {
            struct User: Decodable { let displayName: String? }
            let user: User?
        }

        let id: String?
        let driveType: String?
        let owner: Owner?
        let quota: StorageReply.Quota?

        private enum CodingKeys: String, CodingKey { case id, driveType, owner, quota }

        init(from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            id = try? fields.decode(String.self, forKey: .id)
            driveType = try? fields.decode(String.self, forKey: .driveType)
            owner = try? fields.decode(Owner.self, forKey: .owner)
            quota = try? fields.decode(StorageReply.Quota.self, forKey: .quota)
        }
    }

    struct Collection<Value: Decodable>: Decodable {
        enum CodingKeys: String, CodingKey { case value, continuation = "@odata.nextLink" }
        let value: [Value]
        let continuation: String?
    }

    struct ItemReply: Decodable {
        struct Facet: Decodable {
            private enum Field: CodingKey { case object }
            init(from decoder: any Decoder) throws { _ = try decoder.container(keyedBy: Field.self) }
        }
        struct Parent: Decodable {
            let id: String?
            let driveId: String?
            let driveType: String?
        }
        struct File: Decodable {
            struct Hashes: Decodable {
                let quickXorHash: String?
                let sha1Hash: String?
            }
            let hashes: Hashes?
            let mimeType: String?
        }
        struct Folder: Decodable {
            private enum Field: CodingKey { case childCount }
            let childCount: Int?

            init(from decoder: any Decoder) throws {
                let fields = try decoder.container(keyedBy: Field.self)
                let count = try? fields.decode(Int64.self, forKey: .childCount)
                childCount = count.flatMap { ($0 >= 0 && $0 <= Int64(Int32.max)) ? Int($0) : nil }
            }
        }
        struct SpecialFolder: Decodable { let name: String? }
        struct Publication: Decodable {
            private enum Field: CodingKey { case level }
            let level: OneDrivePublicationStatus?

            init(from decoder: any Decoder) {
                let fields = try? decoder.container(keyedBy: Field.self)
                let raw = try? fields?.decode(String.self, forKey: .level)
                level = raw.flatMap(OneDrivePublicationStatus.init(rawValue:))
            }
        }
        let id: String?
        let name: String?
        let size: Int64?
        let lastModifiedDateTime: String?
        let folder: Folder?
        let file: File?
        let root: Facet?
        let remoteItem: Facet?
        let deleted: Facet?
        let package: Facet?
        let parentReference: Parent?
        let eTag: String?
        let cTag: String?
        let shared: Facet?
        let pendingOperations: Facet?
        let webUrl: String?
        let specialFolder: SpecialFolder?
        let publication: Publication?
    }

    struct MediaReply: Decodable {
        private enum Field: String, CodingKey { case image, photo, video, audio }
        private struct Dimensions: Decodable { let width: Int?; let height: Int? }
        private struct Photo: Decodable { let takenDateTime: String? }
        private struct Video: Decodable {
            let width: Int?
            let height: Int?
            let duration: Int?
            let frameRate: Double?
        }
        private struct Audio: Decodable {
            let duration: Int?
            let artist: String?
            let album: String?
        }
        let item: ItemReply
        private let image: Dimensions?
        private let photo: Photo?
        private let video: Video?
        private let audio: Audio?

        init(from decoder: any Decoder) throws {
            item = try ItemReply(from: decoder)
            let values = try decoder.container(keyedBy: Field.self)
            image = try? values.decode(Dimensions.self, forKey: .image)
            photo = try? values.decode(Photo.self, forKey: .photo)
            video = try? values.decode(Video.self, forKey: .video)
            audio = try? values.decode(Audio.self, forKey: .audio)
        }

        func details(_ kind: OneDriveMediaDetails.Kind) -> OneDriveMediaDetails {
            switch kind {
            case .image:
                let date = photo?.takenDateTime.flatMap { text -> Date? in
                    guard text.utf8.count <= 40 else { return nil }
                    return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text))
                        ?? (try? Date.ISO8601FormatStyle().parse(text))
                }
                return .init(kind: kind, dimensions: Self.dimensions(image?.width, image?.height), durationMilliseconds: nil,
                    framesPerSecond: nil, captureDate: date, artist: nil, album: nil)
            case .video:
                let rate = video?.frameRate.flatMap { $0.isFinite && $0 > 0 && $0 <= 10_000 ? $0 : nil }
                return .init(kind: kind, dimensions: Self.dimensions(video?.width, video?.height),
                    durationMilliseconds: Self.duration(video?.duration), framesPerSecond: rate, captureDate: nil,
                    artist: nil, album: nil)
            case .audio:
                return .init(kind: kind, dimensions: nil, durationMilliseconds: Self.duration(audio?.duration),
                    framesPerSecond: nil, captureDate: nil, artist: Self.displayText(audio?.artist), album: Self.displayText(audio?.album))
            }
        }

        private static func dimensions(_ width: Int?, _ height: Int?) -> OneDriveMediaDetails.Dimensions? {
            guard let width, let height, (1...1_000_000).contains(width), (1...1_000_000).contains(height) else { return nil }
            return .init(width: width, height: height)
        }

        private static func duration(_ value: Int?) -> Int? {
            value.flatMap { (1...2_678_400_000).contains($0) ? $0 : nil }
        }

        private static func displayText(_ value: String?) -> String? {
            guard let text = value?.trimmingCharacters(in: .whitespaces), (1...256).contains(text.utf8.count),
                  !text.unicodeScalars.contains(where: {
                    switch $0.properties.generalCategory {
                    case .control, .format, .lineSeparator, .paragraphSeparator: true
                    default: false
                    }
                  }) else { return nil }
            return text
        }
    }

    struct Item: Sendable {
        let id: String
        let name: String
        let size: Int64?
        let modifiedAt: Date?
        let isFolder: Bool
        let witness: OneDriveContentWitness?
        let stagedWitness: OneDriveContentWitness?
        let isSharedOrPending: Bool
        let isPending: Bool
        let metadataTag: String?
        let publication: OneDrivePublicationStatus?
        let mediaKind: OneDriveMediaDetails.Kind?
        let folderRevision: OneDriveFolderRevision?
        let childCount: Int?
        var canRename: Bool { renameRevision != nil }
        var isEmptyMoveFolder: Bool { isFolder && childCount == 0 && canRename }

        var renameRevision: OneDriveItemRevision? {
            guard !isSharedOrPending, OneDrivePublicationIntent.validName(name) else { return nil }
            if isFolder {
                guard let folderRevision, let tag = WebDAVETag(folderRevision.itemTag), tag.isStrong else { return nil }
                return .init(itemID: id, originalName: name, itemTag: tag.value,
                    contentFingerprint: Data(SHA256.hash(data: Data(folderRevision.contentTag.utf8))), kind: .folder)
            }
            if let activeWitness = witness ?? stagedWitness, let tag = activeWitness.conditionalItemTag {
                return .init(itemID: id, originalName: name, itemTag: tag, contentFingerprint: activeWitness.contentFingerprint)
            }
            if let metadataTag, let tag = WebDAVETag(metadataTag), tag.isStrong {
                return .init(itemID: id, originalName: name, itemTag: tag.value,
                    contentFingerprint: Data(SHA256.hash(data: Data(tag.value.utf8))))
            }
            return nil
        }
        var canDuplicateData: Bool {
            !isSharedOrPending && OneDrivePublicationIntent.validName(name)
                && witness.map { (0...OneDriveUploadSelection.maximumBytes).contains($0.length) } == true
        }
        var stagedCopyLength: Int? {
            guard !isSharedOrPending, OneDrivePublicationIntent.validName(name),
                  let length = (witness ?? stagedWitness)?.length, OneDriveUploadSelection.stagedSizes.contains(length) else { return nil }
            return length
        }

        init?(_ wire: ItemReply, drive: String, parent: String?, allowMissingParentReference: Bool = false) {
            guard let id = wire.id, OneDriveGraph.validID(id), let name = wire.name,
                  (1...512).contains(name.utf8.count), name != ".", name != "..", !name.contains("/"), !name.contains("\\"),
                  !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                  wire.remoteItem == nil, wire.deleted == nil, wire.package == nil,
                  wire.size.map({ $0 >= 0 }) ?? true,
                  (wire.folder == nil) != (wire.file == nil) else { return nil }
            if let parent {
                guard wire.root == nil else { return nil }
                if let actual = wire.parentReference {
                    guard actual.id == parent,
                          OneDriveGraph.matchesDriveID(actual.driveId, drive),
                          actual.driveType.map({ $0 == "personal" || $0 == "business" || $0 == "documentLibrary" }) != false
                    else { return nil }
                } else if !allowMissingParentReference {
                    return nil
                }
            } else {
                guard wire.root != nil, wire.folder != nil, wire.parentReference?.id == nil,
                      wire.parentReference?.driveId.map({ OneDriveGraph.matchesDriveID($0, drive) }) ?? true,
                      wire.parentReference?.driveType.map({ $0 == "personal" || $0 == "business" || $0 == "documentLibrary" }) ?? true else { return nil }
            }
            self.id = id
            self.name = name
            size = wire.size
            modifiedAt = wire.lastModifiedDateTime.flatMap {
                (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse($0))
                    ?? (try? Date.ISO8601FormatStyle().parse($0))
            }
            isFolder = wire.folder != nil
            childCount = wire.folder?.childCount
            isPending = wire.pendingOperations != nil
            isSharedOrPending = wire.shared != nil || isPending
            metadataTag = wire.eTag.flatMap { OneDriveContentWitness.validTag($0) ? $0 : nil }
            publication = wire.publication?.level
            mediaKind = wire.file?.mimeType.flatMap { mime in
                guard mime.utf8.count <= 100,
                      let slash = mime.firstIndex(of: "/"), !mime[mime.index(after: slash)...].isEmpty else { return nil }
                return OneDriveMediaDetails.Kind(rawValue: String(mime[..<slash]).lowercased())
            }
            folderRevision = isFolder ? .init(itemTag: wire.eTag, contentTag: wire.cTag) : nil
            witness = isFolder ? nil : .init(itemTag: wire.eTag, contentTag: wire.cTag, length: wire.size,
                quickXor: wire.file?.hashes?.quickXorHash, sha1: wire.file?.hashes?.sha1Hash)
            if !isFolder, let length = wire.size, OneDriveSession.stagedDownloadSizes.contains(Int(length)) {
                stagedWitness = .init(itemTag: wire.eTag, contentTag: wire.cTag, length: length,
                    quickXor: wire.file?.hashes?.quickXorHash, sha1: wire.file?.hashes?.sha1Hash,
                    maximumBytes: OneDriveSession.stagedDownloadSizes.upperBound)
            } else { stagedWitness = nil }
        }

        func matchesVersion(_ other: Self, forStagedDownload: Bool = false) -> Bool {
            let selected = forStagedDownload ? stagedWitness : witness
            return !isFolder && !other.isFolder && id == other.id && name.utf8.elementsEqual(other.name.utf8)
                && selected != nil && selected == (forStagedDownload ? other.stagedWitness : other.witness)
        }

        func matchesRenameObservation(_ other: Self) -> Bool {
            if !isFolder { return matchesVersion(other) }
            return other.isFolder && id == other.id && name.utf8.elementsEqual(other.name.utf8)
                && folderRevision != nil && folderRevision == other.folderRevision && !isSharedOrPending && !other.isSharedOrPending
        }

        func matchesOriginalRevision(_ intent: OneDriveItemRevision) -> Bool {
            name.utf8.elementsEqual(intent.originalName.utf8) && renameRevision == intent
        }

        func matchesRenamedRevision(_ intent: OneDriveItemRevision) -> Bool {
            guard let current = renameRevision else { return false }
            return current.kind == intent.kind && current.itemID == intent.itemID
                && current.contentFingerprint == intent.contentFingerprint && current.itemTag != intent.itemTag
        }
    }

    static func connect(tokenRequest: URLRequest, allowsChanges: Bool, remembersSignIn: Bool, send: @escaping Transport)
        async throws -> (graph: Self, refreshToken: String?) {
        let budget = 32 << 10
        let reply = try await send(tokenRequest, budget)
        guard reply.status == 200 else {
            throw reply.status == 400 || reply.status == 401 ? OneDriveFailure.incompleteGrant : .apiStatus(reply.status)
        }
        guard reply.body.count <= budget, let token = try? JSONDecoder().decode(TokenReply.self, from: reply.body),
              token.token_type.lowercased() == "bearer",
              remembersSignIn ? token.refresh_token.map(OneDriveSavedGrant.validRefreshToken) == true : token.refresh_token == nil,
              (1...86_400).contains(token.expires_in), (1...16_384).contains(token.access_token.utf8.count),
              token.access_token.utf8.allSatisfy({ (33...126).contains($0) }),
              OneDriveConsent.acceptsScope(token.scope, allowsChanges: allowsChanges, remembersSignIn: remembersSignIn)
        else { throw OneDriveFailure.incompleteGrant }
        let expires = ContinuousClock.now + .seconds(token.expires_in)
        let discover = Self.url("/v1.0/me/drives", fields: "id,driveType,owner,quota")
        let resolvedDrive: Drive
        let needsDirectDriveFallback: Bool
        var candidateDrive: Drive?
        do {
            let discovery: Collection<Drive> = try await fetch(discover, bearer: token.access_token, expires: expires,
                send: send, limit: 128 << 10)
            let candidates = discovery.value.filter { $0.driveType == "personal" || $0.driveType == "business" }
            if candidates.count == 1, let only = candidates.first {
                candidateDrive = only
                needsDirectDriveFallback = false
            } else if candidates.count > 1 || discovery.value.isEmpty {
                needsDirectDriveFallback = true
            } else {
                throw OneDriveFailure.personalDriveUnavailable
            }
        } catch let failure as OneDriveFailure where failure == .unexpectedReply || failure == .accessDenied || failure == .changed || failure == .responseLimit {
            Self.graphLog.notice("OneDrive /me/drives fallback to /me/drive")
            needsDirectDriveFallback = true
        }
        if let candidateDrive {
            resolvedDrive = candidateDrive
        } else if needsDirectDriveFallback {
            let primaryURL = Self.url("/v1.0/me/drive", fields: "id,driveType,owner,quota")
            do {
                resolvedDrive = try await fetch(primaryURL, bearer: token.access_token, expires: expires,
                    send: send, limit: 64 << 10)
            } catch let failure as OneDriveFailure where failure == .unexpectedReply || failure == .changed {
                throw OneDriveFailure.personalDriveUnavailable
            }
        } else {
            throw OneDriveFailure.personalDriveUnavailable
        }
        guard let driveID = resolvedDrive.id, let driveType = resolvedDrive.driveType,
              let driveKind = OneDriveDriveKind(rawValue: driveType), validID(driveID) else {
            throw OneDriveFailure.personalDriveUnavailable
        }
        let drive = resolvedDrive
        let rootURL = Self.url("/v1.0/drives/\(driveID)/root", fields: selectedFields)
        let wire: ItemReply
        do {
            wire = try await fetch(rootURL, bearer: token.access_token, expires: expires, send: send, limit: 64 << 10)
        } catch let failure as OneDriveFailure where failure == .unexpectedReply || failure == .changed {
            throw OneDriveFailure.personalDriveUnavailable
        }
        guard let root = Item(wire, drive: driveID, parent: nil) else { throw OneDriveFailure.personalDriveUnavailable }
        return (.init(send: send, bearer: token.access_token, expires: expires, driveID: driveID, rootID: root.id,
            driveKind: driveKind, allowsChanges: allowsChanges,
            accountDisplayName: ConnectionNickname.normalized(drive.owner?.user?.displayName),
            storageAtSignIn: drive.quota?.status), token.refresh_token)
    }

    func updatingToken(bearer: String, expires: ContinuousClock.Instant) -> Self {
        .init(send: send, bearer: bearer, expires: expires, driveID: driveID, rootID: rootID,
              driveKind: driveKind, allowsChanges: allowsChanges, accountDisplayName: accountDisplayName, storageAtSignIn: storageAtSignIn)
    }

    static func refreshAccessToken(
        grant: OneDriveSavedGrant,
        clientID: String,
        send: @escaping Transport
    ) async throws -> CloudOAuthAccessToken {
        let budget = 32 << 10
        let request = grant.refreshRequest(clientID: clientID)
        let reply = try await send(request, budget)
        guard reply.status == 200 else {
            throw reply.status == 400 || reply.status == 401 ? OneDriveFailure.disconnected : .apiStatus(reply.status)
        }
        guard reply.body.count <= budget, let token = try? JSONDecoder().decode(TokenReply.self, from: reply.body),
              token.token_type.lowercased() == "bearer",
              (1...86_400).contains(token.expires_in), (1...16_384).contains(token.access_token.utf8.count),
              token.access_token.utf8.allSatisfy({ (33...126).contains($0) }),
              OneDriveConsent.acceptsScope(token.scope, allowsChanges: grant.allowsChanges, remembersSignIn: true)
        else { throw OneDriveFailure.disconnected }
        let nextRefresh = token.refresh_token.flatMap { OneDriveSavedGrant.validRefreshToken($0) ? $0 : nil } ?? grant.refreshToken
        return CloudOAuthAccessToken(
            accessToken: token.access_token,
            expiresAt: ContinuousClock.now + .seconds(token.expires_in),
            refreshToken: nextRefresh
        )
    }

    func list(_ folder: OneDriveFolderLocation, maximumPages: Int = Self.maximumPages, downloadRevision: OneDriveFolderRevision? = nil)
        async throws -> OneDrivePage {
        guard folder.nameSearch == nil, folder.segments.count <= Self.maximumDepth else { throw OneDriveFailure.responseLimit }
        let initiallyUnshared = try await validate(folder, matchingRevision: downloadRevision)
        guard downloadRevision == nil || initiallyUnshared else { throw OneDriveFailure.folderDownloadUnavailable }
        let parent = parentID(in: folder)
        let path = "/v1.0/drives/\(driveID)/items/\(parent)/children"
        let pageSize = downloadRevision == nil ? Self.pageSize
            : CloudFolderDownloadProducer.maximumFiles + CloudFolderDownloadProducer.maximumFolders + 1
        var next = Self.url(path, fields: Self.selectedFields, limit: pageSize)
        var seenLinks: Set<URL> = [next], seenIDs: Set<String> = []
        var rows: [OneDriveItem] = []
        var incomplete = false
        for number in 1...maximumPages {
            let reply: Collection<ItemReply> = try await get(next, limit: 1 << 20)
            guard reply.value.count <= pageSize else { throw OneDriveFailure.responseLimit }
            for wire in reply.value {
                guard let item = Item(wire, drive: driveID, parent: parent),
                      item.id != rootID, !folder.segments.contains(where: { $0.id == item.id }) else {
                    incomplete = true
                    continue
                }
                guard seenIDs.insert(item.id).inserted else {
                    incomplete = true
                    continue
                }
                rows.append(.init(item, in: folder))
            }
            guard let link = reply.continuation else { break }
            if downloadRevision != nil && rows.count >= pageSize { incomplete = true; break }
            next = try Self.continuation(link, for: path, pageSize: pageSize)
            guard seenLinks.insert(next).inserted else { throw OneDriveFailure.unexpectedReply }
            if number == maximumPages { incomplete = true }
        }
        let stillUnshared = try await validate(folder, matchingRevision: downloadRevision)
        guard downloadRevision == nil || stillUnshared else { throw OneDriveFailure.folderDownloadUnavailable }
        let ancestors = (0...folder.segments.count).map {
            OneDriveFolderLocation(connectionID: folder.connectionID, segments: Array(folder.segments.prefix($0)))
        }
        return .init(id: UUID(), path: ancestors, items: rows, isIncomplete: incomplete,
            canCreateFolder: allowsChanges && initiallyUnshared && stillUnshared && OneDrivePublicationIntent.supports(folder),
            reconnectIdentity: .init(account: account), driveKind: driveKind, accountDisplayName: accountDisplayName, storageAtSignIn: storageAtSignIn)
    }

    func listSpecialFolder(_ special: OneDriveSpecialFolder, connectionID: UUID) async throws -> OneDrivePage {
        let url = Self.url("/v1.0/me/drive/special/\(special.rawValue)", fields: Self.selectedFields + ",specialFolder")
        func readAlias() async throws -> (selection: Item, parent: String) {
            let wire: ItemReply
            do { wire = try await get(url, limit: 64 << 10) }
            catch let failure as OneDriveFailure where failure == .accessDenied || failure == .changed {
                throw OneDriveFailure.specialFolderUnavailable
            }
            guard wire.specialFolder?.name == special.rawValue, let parent = wire.parentReference?.id,
                  Self.validID(parent), let item = Item(wire, drive: driveID, parent: parent),
                  item.id != rootID, item.isFolder, !item.isPending else { throw OneDriveFailure.specialFolderUnavailable }
            return (item, parent)
        }
        let original = try await readAlias()
        var parent = original.parent
        var seen = Set([original.selection.id])
        var trail: [OneDriveFolderLocation.Segment] = [.init(id: original.selection.id, name: original.selection.name)]
        while parent != rootID {
            guard trail.count < Self.maximumDepth, seen.insert(parent).inserted else { throw OneDriveFailure.specialFolderUnavailable }
            let address = Self.url("/v1.0/drives/\(driveID)/items/\(parent)", fields: Self.selectedFields)
            let wire: ItemReply = try await get(address, limit: 64 << 10)
            guard let next = wire.parentReference?.id, Self.validID(next),
                  let ancestor = Item(wire, drive: driveID, parent: next), ancestor.id == parent, ancestor.isFolder, !ancestor.isPending
            else { throw OneDriveFailure.specialFolderUnavailable }
            trail.append(.init(id: ancestor.id, name: ancestor.name))
            parent = next
        }
        let folder = OneDriveFolderLocation(connectionID: connectionID, segments: Array(trail.reversed()))
        let page = try await list(folder)
        let checked = try await readAlias()
        guard checked.parent == original.parent, checked.selection.id == original.selection.id,
              checked.selection.name.utf8.elementsEqual(original.selection.name.utf8) else { throw OneDriveFailure.changed }
        try await validate(folder)
        return page
    }

    func captureFolderDownload(_ source: OneDriveFolderDownloadSnapshot.Folder,
                               deadline: ContinuousClock.Instant = .now + .seconds(60),
                               maximumSubfolderDepth: Int? = nil) async throws -> OneDriveFolderDownloadSnapshot {
        try Task.checkCancellation()
        guard source.location.nameSearch == nil, let root = source.location.segments.last else {
            throw OneDriveFailure.folderDownloadUnavailable
        }
        let limits = CloudFolderDownloadProducer.self
        var nodes: [DownloadTreeManifest.Node] = []
        var folders: [OneDriveFolderDownloadSnapshot.Folder] = []
        var files: [OneDriveFolderDownloadSnapshot.File] = []
        var knownIDs: Set<String> = [root.id]
        var remainingBytes = CloudDownloadProducer.maximumBufferedBytes

        func capture(_ folder: OneDriveFolderDownloadSnapshot.Folder, at relative: [Data]) async throws {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw OneDriveFailure.unavailable }
            guard relative.count <= limits.maximumDepth, folders.count <= limits.maximumFolders
            else { throw OneDriveFailure.folderDownloadUnavailable }
            let listing = try await list(folder.location, maximumPages: 2, downloadRevision: folder.revision)
            guard !listing.isIncomplete, listing.items.count <= limits.maximumFiles + limits.maximumFolders,
                  relative.count < limits.maximumDepth || listing.items.isEmpty else { throw OneDriveFailure.folderDownloadUnavailable }
            folders.append(folder)
            nodes.append(.init(components: relative, size: nil))
            for row in listing.items.sorted(by: { $0.name.utf8.lexicographicallyPrecedes($1.name.utf8) }) {
                let name = Data(row.name.utf8)
                guard DownloadTreeManifest.localName(name) != nil, !row.entry.isSharedOrPending,
                      knownIDs.insert(row.entry.id).inserted else { throw OneDriveFailure.folderDownloadUnavailable }
                let components = relative + [name]
                if let child = row.folder {
                    if let maximumSubfolderDepth, components.count > maximumSubfolderDepth { throw OneDriveFailure.folderPaneCopyUnavailable }
                    guard let revision = row.entry.folderRevision else { throw OneDriveFailure.folderDownloadUnavailable }
                    try await capture(.init(location: child, revision: revision), at: components)
                } else {
                    guard files.count < limits.maximumFiles, let witness = row.entry.witness, witness.length <= remainingBytes
                    else { throw OneDriveFailure.folderDownloadUnavailable }
                    remainingBytes -= witness.length
                    nodes.append(.init(components: components, size: UInt64(witness.length)))
                    files.append(.init(entry: row.entry, parent: folder))
                }
            }
        }

        try await capture(source, at: [])
        guard try await validate(source.location, matchingRevision: source.revision) else {
            throw OneDriveFailure.folderDownloadUnavailable
        }
        guard ContinuousClock.now < deadline else { throw OneDriveFailure.unavailable }
        guard let manifest = try? DownloadTreeManifest(nodes: nodes) else { throw OneDriveFailure.folderDownloadUnavailable }
        return .init(manifest: manifest, folders: folders, files: files)
    }

    static func filenameQuery(_ text: String) -> String? {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...120).contains(query.utf8.count), !query.contains("/"), !query.contains("\\"),
              !query.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        return query
    }

    /// Uses only the existing checked folder metadata API. The search text
    /// never leaves Traverse, and none of its rows can read or write a file.
    func findNames(_ text: String, beneath scope: OneDriveFolderLocation) async throws -> OneDrivePage {
        guard let query = Self.filenameQuery(text), scope.nameSearch == nil,
              scope.segments.count <= Self.maximumDepth else { throw OneDriveFailure.changed }
        let collection = OneDriveFolderLocation(connectionID: scope.connectionID, segments: scope.segments, nameSearch: query)
        let deadline = ContinuousClock.now + .seconds(12)
        let maximumDepth = min(scope.segments.count + 3, Self.maximumDepth)
        let locale = Locale(identifier: "en_US_POSIX")
        // One page plus two complete route checks per folder. Keep one
        // further route check in reserve to verify the search scope at return.
        var callsRemaining = 72 - (scope.segments.count + 1)
        var folders = [scope], cursor = 0
        var seenIDs = Set<String>(), matches: [String: OneDriveItem] = [:]
        var incomplete = false
        while cursor < folders.count {
            try Task.checkCancellation()
            let folder = folders[cursor]
            let cost = 2 * (folder.segments.count + 1) + 1
            guard cursor < 12, cost <= callsRemaining, ContinuousClock.now < deadline else { incomplete = true; break }
            cursor += 1
            callsRemaining -= cost
            let observed: OneDrivePage
            do { observed = try await list(folder, maximumPages: 1) }
            catch let failure as OneDriveFailure where folder != scope && (failure == .changed || failure == .accessDenied) {
                incomplete = true
                continue
            }
            incomplete = incomplete || observed.isIncomplete
            for row in observed.items {
                let item = row.entry
                guard seenIDs.insert(item.id).inserted else {
                    matches.removeValue(forKey: item.id)
                    incomplete = true
                    continue
                }
                if let child = row.folder {
                    if child.segments.count <= maximumDepth { folders.append(child) }
                    else { incomplete = true }
                }
                guard item.name.range(of: query, options: [.caseInsensitive, .diacriticInsensitive], locale: locale) != nil else { continue }
                guard matches.count < 100 else { incomplete = true; continue }
                matches[item.id] = .init(item, in: folder, isSearchResult: true)
            }
        }
        try await validate(scope)
        let ancestors = (0...scope.segments.count).map {
            OneDriveFolderLocation(connectionID: scope.connectionID, segments: Array(scope.segments.prefix($0)))
        }
        let ordered = matches.values.sorted { ($0.name, $0.containingPath ?? "", $0.entry.id) < ($1.name, $1.containingPath ?? "", $1.entry.id) }
        return .init(id: UUID(), path: ancestors + [collection], items: ordered, isIncomplete: incomplete,
            canCreateFolder: false, reconnectIdentity: .init(account: account), driveKind: driveKind, accountDisplayName: accountDisplayName, storageAtSignIn: storageAtSignIn)
    }

    // A folder remains browseable when Graph reports sharing or a pending
    // operation. Creation must recheck the whole route before making a request.
    @discardableResult
    func validate(_ folder: OneDriveFolderLocation, matchingRevision: OneDriveFolderRevision? = nil) async throws -> Bool {
        let root: ItemReply = try await get(Self.url("/v1.0/drives/\(driveID)/root", fields: Self.selectedFields), limit: 64 << 10)
        guard let root = Item(root, drive: driveID, parent: nil), root.id == rootID else { throw OneDriveFailure.changed }
        var unshared = !root.isSharedOrPending
        var parent = root
        for segment in folder.segments {
            guard Self.validID(segment.id), parent.id != segment.id else { throw OneDriveFailure.changed }
            let url = Self.url("/v1.0/drives/\(driveID)/items/\(segment.id)", fields: Self.selectedFields)
            let wire: ItemReply = try await get(url, limit: 64 << 10)
            guard let checked = Item(wire, drive: driveID, parent: parent.id), checked.isFolder,
                  checked.id == segment.id, checked.name.utf8.elementsEqual(segment.name.utf8) else {
                throw OneDriveFailure.changed
            }
            unshared = unshared && !checked.isSharedOrPending
            parent = checked
        }
        if let matchingRevision, parent.folderRevision != matchingRevision { throw OneDriveFailure.changed }
        return unshared
    }

    func read(_ file: Item, in folder: OneDriveFolderLocation, atMost limit: Int, requiringUnshared: Bool = false,
              downloadFolderRevision: OneDriveFolderRevision? = nil) async throws -> Data {
        guard let witness = file.witness, witness.length <= limit else { throw OneDriveFailure.unsupportedFile }
        try await checkSelectedItem(file, in: folder, requiringUnshared: requiringUnshared, downloadRevision: downloadFolderRevision)
        if witness.length == 0 && !witness.hasHashes { return Data() }
        let body = try await readContent(at: itemPath(file) + "/content", length: witness.length)
        guard try witness.matches(body) else { throw OneDriveFailure.changed }
        try await checkSelectedItem(file, in: folder, requiringUnshared: requiringUnshared, downloadRevision: downloadFolderRevision)
        return body
    }

    func receiveFile(_ file: Item, in folder: OneDriveFolderLocation, into spool: ProviderTransferSpool, receiving receive: Stream,
        confirming current: @escaping @MainActor @Sendable () -> Bool, progress: (@Sendable (Int, Int) async -> Void)?) async throws {
        try await receiveCheckedFile(file, in: folder, stagedDownload: true, receiving: receive,
            confirming: current, progress: progress) { try await spool.append($0, offset: $1) }
    }

    func receiveCheckedFile(_ file: Item, in folder: OneDriveFolderLocation, stagedDownload: Bool,
        requiringUnshared: Bool = false, receiving receive: Stream,
        confirming current: @escaping @MainActor @Sendable () -> Bool, progress: (@Sendable (Int, Int) async -> Void)?,
        appending append: @escaping @Sendable (Data, Int) async throws -> Void) async throws {
        guard let witness = stagedDownload ? file.stagedWitness : file.witness else { throw OneDriveFailure.unsupportedFile }
        try await checkSelectedItem(file, in: folder, requiringUnshared: requiringUnshared, stagedDownload: stagedDownload)
        let verification = OneDriveContentWitness.Stream(witness)
        try await receiveContent(at: itemPath(file) + "/content", length: witness.length, receiving: receive,
            confirming: current, progress: progress) { chunk, offset in
            try await verification.append(chunk, at: offset)
            try await append(chunk, offset)
        }
        guard await current(), await verification.matches() else { throw OneDriveFailure.changed }
        try await checkSelectedItem(file, in: folder, requiringUnshared: requiringUnshared, stagedDownload: stagedDownload)
        guard await current() else { throw OneDriveFailure.changed }
    }

    func receiveContent(at path: String, length: Int, receiving receive: Stream,
        confirming current: @escaping @MainActor @Sendable () -> Bool, progress: (@Sendable (Int, Int) async -> Void)?,
        appending append: @escaping @Sendable (Data, Int) async throws -> Void) async throws {
        guard await current() else { throw OneDriveFailure.changed }
        let request = try await mediaRequest(at: path)
        guard await current() else { throw OneDriveFailure.changed }
        try await receive(request, length, { reply in
            try Self.checkContentReply(reply, length: length)
        }, { chunk, offset in
            try await append(chunk, offset)
            let received = offset + chunk.count
            if received == length || received >> 20 != offset >> 20 {
                guard await current() else { throw OneDriveFailure.changed }
                await progress?(received, length)
            }
        })
        guard await current() else { throw OneDriveFailure.changed }
    }

    func itemPath(_ file: Item) -> String { "/v1.0/drives/\(driveID)/items/\(file.id)" }

    func checkSelectedItem(_ file: Item, in folder: OneDriveFolderLocation, requiringUnshared: Bool = false,
                                       downloadRevision: OneDriveFolderRevision? = nil, stagedDownload: Bool = false) async throws {
        let parent = folder.segments.last?.id ?? rootID
        let unshared = try await validate(folder, matchingRevision: downloadRevision)
        if requiringUnshared && !unshared { throw OneDriveFailure.changesUnavailable }
        if downloadRevision != nil && !unshared { throw OneDriveFailure.folderDownloadUnavailable }
        let metadata: ItemReply = try await get(Self.url(itemPath(file), fields: Self.selectedFields), limit: 64 << 10)
        guard let current = Item(metadata, drive: driveID, parent: parent), file.matchesVersion(current, forStagedDownload: stagedDownload),
              !requiringUnshared || current.canDuplicateData || current.stagedCopyLength != nil,
              downloadRevision == nil || !current.isSharedOrPending else {
            throw OneDriveFailure.changed
        }
    }

    func readContent(at path: String, length: Int) async throws -> Data {
        let reply = try await send(mediaRequest(at: path), length)
        try Self.checkContentReply(reply, length: length)
        guard reply.body.count == length else { throw OneDriveFailure.changed }
        try Task.checkCancellation()
        return reply.body
    }

    func readThumbnail(_ file: Item, in folder: OneDriveFolderLocation) async throws -> CloudRasterSnapshot {
        try await checkSelectedItem(file, in: folder, stagedDownload: true)
        let path = itemPath(file) + "/thumbnails/0/large/content"
        let request: URLRequest
        do { request = try await mediaRequest(at: path) }
        catch let failure as OneDriveFailure where failure == .apiStatus(404) {
            throw ArchiveImagePreviewFailure.invalidImage
        }
        let limit = 2 << 20
        let reply = try await send(request, limit)
        guard reply.status == 200, (1...limit).contains(reply.body.count),
              reply.headers["Content-Range"] == nil,
              reply.headers["Content-Encoding"].map({ $0.lowercased() == "identity" }) != false
        else { throw ArchiveImagePreviewFailure.invalidImage }
        let name: String
        if reply.body.starts(with: [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]) { name = "Thumbnail.png" }
        else if reply.body.starts(with: [0xff, 0xd8, 0xff]) { name = "Thumbnail.jpg" }
        else { throw ArchiveImagePreviewFailure.invalidImage }
        let snapshot = try await CloudRasterSnapshot.decode(reply.body, named: name)
        try await checkSelectedItem(file, in: folder, stagedDownload: true)
        return snapshot
    }

    func mediaRequest(at path: String) async throws -> URLRequest {
        let request = try Self.graphRequest(Self.url(path), bearer: bearer, expires: expires)
        let redirect = try await send(request, 0)
        guard redirect.status == 302 else { throw OneDriveFailure.apiStatus(redirect.status) }
        guard let text = redirect.headers["Location"], (1...16_384).contains(text.utf8.count),
              text.utf8.allSatisfy({ (33...126).contains($0) }), let download = URL(string: text),
              download.absoluteString == text, Self.isConsumerContentURL(download) else {
            throw OneDriveFailure.unverifiedDownloadAddress
        }
        var downloadRequest = URLRequest(url: download)
        downloadRequest.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        try Task.checkCancellation()
        return downloadRequest
    }

    static func checkContentReply(_ reply: BoundedProviderHTTPS.Reply, length: Int) throws {
        guard reply.status == 200 else { throw OneDriveFailure.apiStatus(reply.status) }
        guard reply.headers["Content-Range"] == nil,
              reply.headers["Content-Encoding"].map({ $0.lowercased() == "identity" }) != false,
              reply.headers["Content-Length"].map({ Int($0) == length }) != false else { throw OneDriveFailure.changed }
    }

    static func transportFailure(_ failure: BoundedProviderHTTPS.Failure) -> OneDriveFailure {
        switch failure {
        case .invalidAddress: .invalidConfiguration
        case .unexpectedReply: .unexpectedReply
        case .responseLimit: .responseLimit
        case .unavailable: .unavailable
        }
    }

    func get<Value: Decodable>(_ url: URL, limit: Int) async throws -> Value {
        try await Self.fetch(url, bearer: bearer, expires: expires, send: send, limit: limit)
    }

    static func fetch<Value: Decodable>(_ url: URL, bearer: String, expires: ContinuousClock.Instant,
                                                send: Transport, limit: Int) async throws -> Value {
        var request = try graphRequest(url, bearer: bearer, expires: expires)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let reply = try await send(request, limit)
        try Task.checkCancellation()
        return try decode(reply, limit: limit)
    }

    static func decode<Value: Decodable>(_ reply: BoundedProviderHTTPS.Reply, limit: Int) throws -> Value {
        guard reply.status == 200 else {
            let code = (try? JSONDecoder().decode(ErrorReply.self, from: reply.body))?.error.code ?? "none"
            graphLog.notice("OneDrive Graph HTTP error: status=\(reply.status) code=\(code, privacy: .public) type=\(String(describing: Value.self), privacy: .public)")
            throw OneDriveFailure.apiStatus(reply.status)
        }
        guard reply.body.count <= limit else { throw OneDriveFailure.responseLimit }
        guard let decoded = try? JSONDecoder().decode(Value.self, from: reply.body) else {
            graphLog.notice("OneDrive Graph decode failed: type=\(String(describing: Value.self), privacy: .public) bytes=\(reply.body.count)")
            throw OneDriveFailure.unexpectedReply
        }
        return decoded
    }

    static func graphRequest(_ url: URL, bearer: String, expires: ContinuousClock.Instant) throws -> URLRequest {
        try Task.checkCancellation()
        guard ContinuousClock.now < expires else { throw OneDriveFailure.disconnected }
        guard isGraphURL(url) else { throw OneDriveFailure.invalidConfiguration }
        var request = URLRequest(url: url)
        request.setValue("Bearer " + bearer, forHTTPHeaderField: "Authorization")
        return request
    }

    static func url(_ path: String, fields: String? = nil, limit: Int? = nil, includingDeletedItem: Bool = false) -> URL {
        var parts = URLComponents()
        parts.scheme = "https"
        parts.host = "graph.microsoft.com"
        parts.path = path
        var query: [URLQueryItem] = []
        if let fields { query.append(.init(name: "$select", value: fields)) }
        if let limit { query.append(.init(name: "$top", value: String(limit))) }
        if includingDeletedItem { query.append(.init(name: "includeDeletedItems", value: "true")) }
        parts.queryItems = query.isEmpty ? nil : query
        return parts.url!
    }

    static func isGraphURL(_ url: URL) -> Bool {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        return parts.scheme == "https" && parts.host == "graph.microsoft.com" && parts.path.hasPrefix("/v1.0/")
            && parts.user == nil && parts.password == nil && parts.port == nil && parts.fragment == nil
    }

    static func isCreateFolderURL(_ url: URL) -> Bool {
        guard isGraphURL(url), url.query == nil else { return false }
        let parts = url.path.split(separator: "/")
        return parts.count == 6 && parts[1] == "drives" && validID(String(parts[2])) && parts[3] == "items"
            && validID(String(parts[4])) && parts[5] == "children"
    }

    static func isNewUploadSessionURL(_ url: URL) -> Bool {
        guard isGraphURL(url), url.query == nil else { return false }
        let parts = url.path.split(separator: "/")
        return parts.count == 7 && parts[1] == "drives" && validID(String(parts[2])) && parts[3] == "items"
            && parts[4].hasSuffix(":") && validID(String(parts[4].dropLast()))
            && parts[5].hasSuffix(":") && OneDrivePublicationIntent.validName(String(parts[5].dropLast()))
            && parts[6] == "createUploadSession"
    }

    static let refuseNameConflict = URLQueryItem(name: "@microsoft.graph.conflictBehavior", value: "fail")

    static func isCreateEmptyTextRequest(_ request: URLRequest) -> Bool {
        guard request.httpMethod == "PUT", let url = request.url, isGraphURL(url),
              URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems == [refuseNameConflict],
              request.httpBody?.isEmpty == true, request.httpBodyStream == nil,
              request.value(forHTTPHeaderField: "If-None-Match") == "*",
              request.value(forHTTPHeaderField: "Content-Type") == "text/plain" else { return false }
        let parts = url.path.split(separator: "/", omittingEmptySubsequences: false)
        return parts.count == 8 && parts[0].isEmpty && parts[1] == "v1.0" && parts[2] == "drives" && validID(String(parts[3]))
            && parts[4] == "items" && parts[5].hasSuffix(":") && validID(String(parts[5].dropLast()))
            && parts[6].hasSuffix(":") && OneDrivePublicationIntent.validName(String(parts[6].dropLast())) && parts[7] == "content"
    }

    static func isRenameRequest(_ request: URLRequest) -> Bool {
        guard request.httpMethod == "PATCH", let url = request.url, isGraphURL(url), url.query == nil,
              let etag = request.value(forHTTPHeaderField: "If-Match"), WebDAVETag(etag)?.isStrong == true,
              request.value(forHTTPHeaderField: "Content-Type") == "application/json",
              let bytes = request.httpBody, (1...4_096).contains(bytes.count),
              let payload = try? JSONDecoder().decode([String: String].self, from: bytes), payload.count == 1,
              payload["name"].map(OneDrivePublicationIntent.validName) == true else { return false }
        let parts = url.path.split(separator: "/")
        return parts.count == 5 && parts[1] == "drives" && validID(String(parts[2])) && parts[3] == "items"
            && validID(String(parts[4]))
    }

    static func isMoveRequest(_ request: URLRequest) -> Bool {
        guard request.httpMethod == "PATCH", let url = request.url, isGraphURL(url), url.query == nil,
              let etag = request.value(forHTTPHeaderField: "If-Match"), WebDAVETag(etag)?.isStrong == true,
              request.value(forHTTPHeaderField: "Content-Type") == "application/json",
              let bytes = request.httpBody, (1...512).contains(bytes.count),
              let payload = try? JSONDecoder().decode([String: [String: String]].self, from: bytes), payload.count == 1,
              let parent = payload["parentReference"], parent.count == 1, let id = parent["id"], validID(id) else { return false }
        let parts = url.path.split(separator: "/")
        return parts.count == 5 && parts[1] == "drives" && validID(String(parts[2])) && parts[3] == "items"
            && validID(String(parts[4])) && id != parts[4]
    }

    static func isTrashRequest(_ request: URLRequest) -> Bool {
        guard request.httpMethod == "DELETE", let url = request.url, isGraphURL(url), url.query == nil,
              request.httpBody == nil, request.httpBodyStream == nil, request.value(forHTTPHeaderField: "Prefer") == nil,
              let header = request.value(forHTTPHeaderField: "If-Match"), WebDAVETag(header)?.isStrong == true else { return false }
        let parts = url.path.split(separator: "/")
        return parts.count == 5 && parts[1] == "drives" && validID(String(parts[2])) && parts[3] == "items"
            && validID(String(parts[4]))
    }

    static func isVersionRestoreRequest(_ request: URLRequest) -> Bool {
        guard request.httpMethod == "POST", let url = request.url, isGraphURL(url), url.query == nil,
              request.httpBody == nil, request.httpBodyStream == nil,
              request.value(forHTTPHeaderField: "Content-Type") == "application/json" else { return false }
        let parts = url.path.split(separator: "/")
        return parts.count == 8 && parts[1] == "drives" && validID(String(parts[2])) && parts[3] == "items"
            && validID(String(parts[4])) && parts[5] == "versions" && OneDriveVersionMetadata.validID(String(parts[6]))
            && parts[7] == "restoreVersion"
    }

    static func isSharePointUploadHost(_ url: URL) -> Bool {
        guard let host = URLComponents(url: url, resolvingAgainstBaseURL: false)?.host?.lowercased() else { return false }
        return isSharePointHost(host)
            || host == "my.microsoftpersonalcontent.com"
            || host.hasSuffix(".microsoftpersonalcontent.com")
    }

    static func isUploadAddress(_ url: URL) -> Bool {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false), let host = parts.host?.lowercased(),
              parts.scheme == "https", parts.user == nil, parts.password == nil, parts.port == nil,
              parts.fragment == nil,
              (5...5_000).contains(parts.percentEncodedPath.utf8.count),
              !parts.path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { return false }
        if host.hasSuffix(".up.1drv.com"), parts.percentEncodedPath.hasPrefix("/up/") { return true }
        if host == "my.microsoftpersonalcontent.com" || host.hasSuffix(".microsoftpersonalcontent.com") {
            return parts.percentEncodedPath.contains("/_api/") || parts.percentEncodedPath.hasPrefix("/up/")
        }
        if isSharePointHost(host), parts.percentEncodedPath.contains("/_api/") { return true }
        if host == "api.onedrive.com" || host.hasSuffix(".onedrive.com")
            || host.hasSuffix(".1drv.com")
            || host == "storage.live.com" || host.hasSuffix(".storage.live.com")
            || host.hasSuffix(".svc.ms") {
            return parts.percentEncodedPath.hasPrefix("/")
        }
        return false
    }

    static func isConsumerContentURL(_ url: URL) -> Bool {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false), let host = parts.host?.lowercased(),
              parts.scheme == "https", parts.user == nil, parts.password == nil, parts.port == nil,
              parts.fragment == nil, parts.path.hasPrefix("/"), parts.path.count > 1 else { return false }
        return host.hasSuffix(".files.1drv.com")
            || host == "storage.live.com" || host.hasSuffix(".storage.live.com")
            || host == "my.microsoftpersonalcontent.com" || host.hasSuffix(".microsoftpersonalcontent.com")
            || isSharePointHost(host)
            || host.hasSuffix(".svc.ms")
    }

    static func continuation(_ text: String, for path: String, pageSize: Int) throws -> URL {
        guard (1...8_192).contains(text.utf8.count), text.utf8.allSatisfy({ (33...126).contains($0) }),
              let url = URL(string: text), isGraphURL(url),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              Self.continuationPathMatches(parts.path, expected: path),
              let query = parts.queryItems, (1...8).contains(query.count) else { throw OneDriveFailure.unexpectedReply }
        var fields: [String: String] = [:]
        for item in query {
            guard let value = item.value, fields.updateValue(value, forKey: item.name.lowercased()) == nil else {
                throw OneDriveFailure.unexpectedReply
            }
        }
        let allowedKeys: Set<String> = ["$skiptoken", "skiptoken", "$skip", "skip", "$select", "select", "$top", "top", "$orderby", "orderby"]
        let token = fields["$skiptoken"] ?? fields["skiptoken"] ?? fields["$skip"] ?? fields["skip"]
        guard Set(fields.keys).isSubset(of: allowedKeys),
              let token, (1...4_096).contains(token.utf8.count),
              token.utf8.allSatisfy({ $0 >= 32 && $0 != 127 }) else { throw OneDriveFailure.unexpectedReply }
        if let topStr = fields["$top"] ?? fields["top"], let topVal = Int(topStr), !(1...max(pageSize, 1000)).contains(topVal) {
            throw OneDriveFailure.unexpectedReply
        }
        return url
    }

    private static func continuationPathMatches(_ actual: String, expected: String) -> Bool {
        if actual == expected { return true }
        // SharePoint / OneDrive for Business @odata.nextLink uses OData function syntax:
        // /v1.0/drives('b!...')/items('01...')/children or /v1.0/drives('b!...')/root/children
        let segments = expected.split(separator: "/")
        guard segments.count == 6, segments[0] == "v1.0", segments[1] == "drives",
              segments[3] == "items", segments[5] == "children" else { return false }
        let odataPath = "/v1.0/drives('\(segments[2])')/items('\(segments[4])')/children"
        if actual == odataPath { return true }
        let rootODataPath = "/v1.0/drives('\(segments[2])')/root/children"
        let rootSlashPath = "/v1.0/drives/\(segments[2])/root/children"
        return actual == rootODataPath || actual == rootSlashPath
    }

    static func matchesDriveID(_ actual: String?, _ expected: String) -> Bool {
        guard let actual else { return false }
        if actual == expected { return true }
        return expected.allSatisfy(\.isHexDigit) && actual.caseInsensitiveCompare(expected) == .orderedSame
    }

    static func validID(_ value: String) -> Bool {
        OneDrivePublicationIntent.validItemID(value)
    }

}
