import ExplorerCore
import FileOperations
import Foundation

@_spi(ApplicationOwnership)
public struct DropboxTextEditOrigin: Sendable, CustomReflectable {
    let folder: DropboxFolderLocation
    let account: Data
    let original: DropboxFileVersion
    public var name: String { original.name }
    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }

    public func matchesDisplayedRevision(in page: DropboxPage) -> Bool {
        page.folder == folder && page.reconnectIdentity.account == account && page.canSaveOriginalText && page.items.contains { item in
            item.entry.revision == original.revision && original.matches(item.entry, at: original.name, in: page.textUpdateParent)
        }
    }
}

@_spi(ApplicationOwnership)
public struct DropboxTextDraftSnapshot: Sendable {
    public let contents: TextDocumentValue
    public let origin: DropboxTextEditOrigin?
}

@_spi(ApplicationOwnership)
public enum DropboxTextUpdateOutcome: Sendable {
    case unchanged
    case saved(DropboxTextEditOrigin, localRecordRetained: Bool)
    case conflict
    case needsReview
    case stoppedWithLocalRecord
}

@_spi(ApplicationOwnership)
public enum DropboxVersionRestoreOutcome: Sendable {
    case unchanged
    case restored(localRecordRetained: Bool)
    case conflict
    case needsReview
    case stoppedWithLocalRecord
}

/// The terminal folder holds the full path. Keep the preceding IDs and exact
/// display names so a cold review can reconstruct and check the same route.
struct DropboxPersonalTextAncestry: Codable, Equatable, Sendable {
    private struct Ancestor: Codable, Equatable, Sendable {
        let id: String
        let name: String
    }

    private let preceding: [Ancestor]

    init?(_ location: DropboxFolderLocation) {
        guard location.nameSearch == nil, let parent = DropboxPublicationFolder(location) else { return nil }
        preceding = location.segments.dropLast().map { .init(id: $0.fileID, name: $0.displayName) }
        guard let folders = folders(endingAt: parent), folders.count == location.segments.count,
              zip(folders, location.segments).allSatisfy({ folder, segment in
                  folder.wirePath.utf8.elementsEqual(segment.wirePath.utf8)
              }) else { return nil }
    }

    func folders(endingAt parent: DropboxPublicationFolder) -> [DropboxPublicationFolder]? {
        let parts = parent.wirePath.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        guard parent.isValid, !preceding.isEmpty, preceding.count == parts.count - 1 else { return nil }
        var prefix = ""
        var folders: [DropboxPublicationFolder] = []
        for (ancestor, part) in zip(preceding, parts) {
            prefix += "/" + String(part)
            guard let folder = DropboxPublicationFolder(id: ancestor.id, name: ancestor.name, wirePath: prefix) else { return nil }
            folders.append(folder)
        }
        folders.append(parent)
        guard Set(folders.map(\.id)).count == folders.count else { return nil }
        return folders
    }
}

struct DropboxContentUpdate: Codable, Equatable, Sendable {
    let original: DropboxFileVersion
    let byteCount: Int64
    let digest: String
    let earlierRevision: String?
    let personalAncestry: DropboxPersonalTextAncestry?
    let personalVersionRestore: Bool?

    init(original: DropboxFileVersion, byteCount: Int64, digest: String, earlierRevision: String?,
         personalAncestry: DropboxPersonalTextAncestry?, personalVersionRestore: Bool? = nil) {
        self.original = original
        self.byteCount = byteCount
        self.digest = digest
        self.earlierRevision = earlierRevision
        self.personalAncestry = personalAncestry
        self.personalVersionRestore = personalVersionRestore
    }

    static func maximumBytes(restoring: Bool, personalRestore: Bool) -> Int {
        if personalRestore { return DropboxSession.maximumTextBytes }
        return restoring ? DropboxSession.maximumVersionRestoreBytes : DropboxSession.maximumDraftTextBytes
    }

    var isValid: Bool {
        let limit = Self.maximumBytes(restoring: earlierRevision != nil, personalRestore: personalVersionRestore == true)
        return original.isValid && original.byteCount <= limit && (0...Int64(limit)).contains(byteCount)
            && earlierRevision.map { DropboxEntry.validRevision($0) && $0 != original.revision } != false
            && (personalVersionRestore == nil || personalVersionRestore == true && earlierRevision != nil)
            && (personalAncestry == nil || earlierRevision == nil || personalVersionRestore == true)
            && DropboxEntry.validDigest(digest) && (byteCount != original.byteCount || digest != original.digest)
    }

    func matches(_ candidate: DropboxEntry, in folder: DropboxPublicationFolder?) -> Bool {
        candidate.isWritableFile(in: folder) && candidate.id == original.fileID && candidate.revision != original.revision
            && candidate.name.utf8.elementsEqual(original.name.utf8)
            && candidate.byteCount == byteCount && candidate.contentHash == digest
    }
}

extension DropboxClient {
    private struct UpdateArgument: Encodable {
        struct Mode: Encodable {
            enum CodingKeys: String, CodingKey { case tag = ".tag", update }
            let tag = "update"
            let update: String
        }
        let path: String
        let mode: Mode
        let autorename = false
        let strict_conflict = true
        let content_hash: String
    }

    enum UpdateReply: Sendable { case accepted(DropboxEntry), conflict }

    func allowsPersonalTextUpdate(_ intent: DropboxPublicationIntent) -> Bool {
        guard access == .personalDropbox, allowsPersonalTextUpdates, intent.account == account, intent.kind == .update,
              let update = intent.update, update.earlierRevision == nil || update.personalVersionRestore == true,
              (try? intent.validate()) != nil else { return false }
        return update.personalAncestry != nil || intent.folder.map(\.isDirectChildOfRoot) != false
    }

    func checkTextUpdateRevision(_ version: DropboxFileVersion, parent: DropboxPublicationFolder?, in folder: DropboxFolderLocation,
                                 ancestry: DropboxPersonalTextAncestry?) async throws {
        if let ancestry {
            guard access == .personalDropbox, let parent, DropboxPublicationFolder(folder) == parent,
                  try await matchesPersonalTextParent(parent, ancestry: ancestry) else { throw DropboxFailure.changed }
        } else {
            try await checkUploadFolder(parent, in: folder)
        }
        try await checkWritableFile(version, in: parent)
        if access == .personalDropbox, let parent, try await !matchesPersonalTextParent(parent, ancestry: ancestry) {
            throw DropboxFailure.changed
        }
    }

    func submitUpdate(_ intent: DropboxPublicationIntent, contents: Data) async throws -> UpdateReply {
        let personalUpdate = allowsPersonalTextUpdate(intent)
        guard allowsNewItems || personalUpdate, intent.account == account,
              let update = intent.update, update.isValid, contents.count == update.byteCount,
              update.personalAncestry == nil || personalUpdate,
              update.personalVersionRestore != true || personalUpdate,
              update.earlierRevision == nil || access == .appFolder && allowsNewItems || personalUpdate
        else { throw DropboxFailure.changed }
        let request = UpdateArgument(path: update.original.fileID, mode: .init(update: update.original.revision),
            content_hash: update.digest)
        let argument = Self.httpArgument(try JSONEncoder().encode(request))
        let reply = try await self.request(.upload, body: contents, maximum: 256 << 10, argument: argument,
            personalPublication: personalUpdate ? intent : nil)
        if reply.status == 409, (try? JSONDecoder().decode(PathError.self, from: reply.body))?.isConflict == true {
            return .conflict
        }
        guard reply.status == 200 else { throw DropboxFailure.apiStatus(reply.status) }
        guard let wire = try? JSONDecoder().decode(DropboxEntry.Wire.self, from: reply.body),
              let accepted = DropboxEntry(wire, expecting: .file), update.matches(accepted, in: intent.folder)
        else { throw DropboxFailure.changed }
        return .accepted(accepted)
    }

    private func currentUpdateParent(_ intent: DropboxPublicationIntent) async throws -> Bool {
        guard let folder = intent.folder else { return true }
        let ancestry = intent.update?.personalAncestry
        if access == .personalDropbox { return try await matchesPersonalTextParent(folder, ancestry: ancestry) }
        guard ancestry == nil, let current = try await observed(folder.id) else { return false }
        return folder.matches(current)
    }

    private func matchesPersonalTextParent(_ parent: DropboxPublicationFolder, ancestry: DropboxPersonalTextAncestry?) async throws -> Bool {
        let folders: [DropboxPublicationFolder]
        if let ancestry {
            guard let checked = ancestry.folders(endingAt: parent) else { return false }
            folders = checked
        } else {
            guard parent.isDirectChildOfRoot else { return false }
            folders = [parent]
        }
        for folder in folders {
            guard let named = try await observed(folder.wirePath), folder.matches(named), named.hasWritableFolderShape,
                  let byID = try await observed(folder.id), folder.matches(byID), byID.hasWritableFolderShape else { return false }
        }
        return true
    }

    func updateReadback(_ intent: DropboxPublicationIntent, matching accepted: DropboxEntry? = nil) async throws -> DropboxEntry? {
        guard intent.account == account, let update = intent.update else { throw DropboxFailure.changed }
        let path = (intent.folder?.wirePath ?? "") + update.original.path
        guard try await currentUpdateParent(intent), let byName = try await observed(path, checkingExplicitMembers: true),
              update.matches(byName, in: intent.folder), byName.hasExplicitSharedMembers == false,
              let byID = try await observed(update.original.fileID, checkingExplicitMembers: true),
              update.matches(byID, in: intent.folder), byID.hasExplicitSharedMembers == false, byID.matchesFileVersion(byName),
              accepted.map({ byID.matchesFileVersion($0) }) != false, try await currentUpdateParent(intent) else { return nil }
        return byID
    }

    func checkUpdate(_ intent: DropboxPublicationIntent, checkingEarlierRevisions: Bool) async throws -> DropboxPublicationState {
        guard let update = intent.update else { throw DropboxFailure.changed }
        if checkingEarlierRevisions { return try await checkUpdateIncludingEarlierRevisions(intent, update: update) }
        if try await updateReadback(intent) != nil { return .updatedRevisionVisible }
        let path = (intent.folder?.wirePath ?? "") + update.original.path
        if try await currentUpdateParent(intent), let byName = try await observed(path, checkingExplicitMembers: true),
           update.original.matchesOriginal(byName, in: intent.folder), let byID = try await observed(update.original.fileID, checkingExplicitMembers: true),
           update.original.matchesOriginal(byID, in: intent.folder), byID.matchesFileVersion(byName), try await currentUpdateParent(intent) {
            return .originalRevisionStillVisible
        }
        return .locationUnconfirmed
    }

    private func checkUpdateIncludingEarlierRevisions(_ intent: DropboxPublicationIntent, update: DropboxContentUpdate)
        async throws -> DropboxPublicationState {
        guard let current = try await updateFileForReview(intent, original: update.original) else { return .locationUnconfirmed }
        if update.matches(current, in: intent.folder) { return .updatedRevisionVisible }
        if update.original.matchesOriginal(current, in: intent.folder) { return .originalRevisionStillVisible }
        guard current.revision != update.original.revision,
              try await hasMatchingEarlierUpdateRevision(update, current: current, in: intent.folder),
              let final = try await updateFileForReview(intent, original: update.original),
              final.matchesFileVersion(current), final.modifiedAt == current.modifiedAt else { return .locationUnconfirmed }
        return .matchingEarlierRevision
    }

    private func updateFileForReview(_ intent: DropboxPublicationIntent, original: DropboxFileVersion) async throws -> DropboxEntry? {
        let path = (intent.folder?.wirePath ?? "") + original.path
        guard intent.account == account, try await currentUpdateParent(intent),
              let byName = try await observed(path, checkingExplicitMembers: true),
              byName.id == original.fileID, byName.name.utf8.elementsEqual(original.name.utf8),
              byName.isWritableFile(in: intent.folder), byName.hasExplicitSharedMembers == false,
              let byID = try await observed(original.fileID, checkingExplicitMembers: true),
              byID.matchesFileVersion(byName), byID.modifiedAt == byName.modifiedAt,
              byID.isWritableFile(in: intent.folder), byID.hasExplicitSharedMembers == false,
              try await currentUpdateParent(intent) else { return nil }
        return byID
    }
}
