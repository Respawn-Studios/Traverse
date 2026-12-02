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

struct DropboxContentUpdate: Codable, Equatable, Sendable {
    let original: DropboxFileVersion
    let byteCount: Int64
    let digest: String
    let earlierRevision: String?

    var isValid: Bool {
        let limit = earlierRevision == nil ? DropboxSession.maximumTextBytes : DropboxSession.maximumVersionRestoreBytes
        return original.isValid && original.byteCount <= limit && (0...Int64(limit)).contains(byteCount)
            && earlierRevision.map { DropboxEntry.validRevision($0) && $0 != original.revision } != false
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
        access == .personalDropbox && allowsPersonalTextUpdates && intent.account == account
            && intent.kind == .update && intent.folder.map(\.isDirectChildOfRoot) != false
            && intent.update?.isValid == true && intent.update?.earlierRevision == nil
    }

    func checkTextUpdateRevision(_ version: DropboxFileVersion, parent: DropboxPublicationFolder?, in folder: DropboxFolderLocation) async throws {
        try await checkUploadFolder(parent, in: folder)
        try await checkWritableFile(version, in: parent)
        if access == .personalDropbox, let parent, try await !matchesPersonalTextParent(parent) {
            throw DropboxFailure.changed
        }
    }

    func submitUpdate(_ intent: DropboxPublicationIntent, contents: Data) async throws -> UpdateReply {
        let personalUpdate = allowsPersonalTextUpdate(intent)
        guard allowsNewItems || personalUpdate, intent.account == account,
              let update = intent.update, update.isValid, contents.count == update.byteCount,
              update.earlierRevision == nil || access == .appFolder && allowsNewItems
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
        if access == .personalDropbox { return try await matchesPersonalTextParent(folder) }
        guard let current = try await observed(folder.id) else { return false }
        return folder.matches(current)
    }

    private func matchesPersonalTextParent(_ folder: DropboxPublicationFolder) async throws -> Bool {
        guard folder.isDirectChildOfRoot,
              let named = try await observed(folder.wirePath), folder.matches(named), named.hasWritableFolderShape,
              let byID = try await observed(folder.id), folder.matches(byID), byID.hasWritableFolderShape else { return false }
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

    func checkUpdate(_ intent: DropboxPublicationIntent) async throws -> DropboxPublicationState {
        guard let update = intent.update else { throw DropboxFailure.changed }
        if try await updateReadback(intent) != nil { return .updatedRevisionVisible }
        let path = (intent.folder?.wirePath ?? "") + update.original.path
        if try await currentUpdateParent(intent), let byName = try await observed(path, checkingExplicitMembers: true),
           update.original.matchesOriginal(byName, in: intent.folder), let byID = try await observed(update.original.fileID, checkingExplicitMembers: true),
           update.original.matchesOriginal(byID, in: intent.folder), byID.matchesFileVersion(byName), try await currentUpdateParent(intent) {
            return .originalRevisionStillVisible
        }
        return .locationUnconfirmed
    }
}
