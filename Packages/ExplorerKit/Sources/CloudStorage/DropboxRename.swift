import Foundation

struct DropboxFileVersion: Codable, Equatable, Sendable {
    let fileID: String
    let name: String
    let revision: String
    let byteCount: Int64
    let digest: String

    init?(_ source: DropboxEntry, in folder: DropboxPublicationFolder? = nil) {
        guard source.isWritableFile(in: folder), let revision = source.revision, let byteCount = source.byteCount,
              let digest = source.contentHash else { return nil }
        fileID = source.id
        name = source.name
        self.revision = revision
        self.byteCount = byteCount
        self.digest = digest
    }

    var path: String { "/" + name }
    var isValid: Bool {
        DropboxEntry.validIdentifier(fileID, prefix: "id:") && DropboxPublicationIntent.validName(name)
            && DropboxEntry.validRevision(revision) && byteCount >= 0 && DropboxEntry.validDigest(digest)
    }

    func matches(_ observed: DropboxEntry, at name: String, in folder: DropboxPublicationFolder? = nil) -> Bool {
        observed.isWritableFile(in: folder) && observed.id == fileID && observed.name.utf8.elementsEqual(name.utf8)
            && observed.byteCount == byteCount && observed.contentHash == digest
    }

    func matchesOriginal(_ observed: DropboxEntry, in folder: DropboxPublicationFolder? = nil) -> Bool {
        matches(observed, at: name, in: folder) && observed.revision == revision && observed.hasExplicitSharedMembers == false
    }
}

enum DropboxRenameSource: Equatable, Sendable {
    case file(DropboxFileVersion)
    case folder(DropboxPublicationFolder, requiresEmpty: Bool)

    var id: String {
        switch self { case .file(let file): file.fileID; case .folder(let folder, _): folder.id }
    }
    var name: String {
        switch self { case .file(let file): file.name; case .folder(let folder, _): folder.name }
    }
    var isFolder: Bool {
        if case .folder = self { return true }
        return false
    }
    var requiresEmptyFolder: Bool {
        if case .folder(_, true) = self { return true }
        return false
    }
    var renamedState: DropboxPublicationState { isFolder ? .renamedFolderVisible : .renamedFileVisible }
    var movedState: DropboxPublicationState { isFolder ? .movedFolderVisible : .movedFileVisible }
    var originalState: DropboxPublicationState { isFolder ? .originalFolderStillVisible : .originalFileStillVisible }

    func recordVersion(in parent: DropboxPublicationFolder?) -> Int {
        switch self {
        case .file: return parent == nil ? 2 : 7
        case .folder(_, true): return parent == nil ? 8 : 9
        case .folder(_, false): return parent == nil ? 13 : 14
        }
    }

    func isValid(in parent: DropboxPublicationFolder?) -> Bool {
        switch self {
        case .file(let file): file.isValid
        case .folder(let folder, _): folder.isValid && DropboxPublicationIntent.matchesName(folder.wirePath, (parent?.wirePath ?? "") + "/" + name)
        }
    }

    func matches(_ row: DropboxEntry, at name: String, in parent: DropboxPublicationFolder?) -> Bool {
        switch self {
        case .file(let file): return file.matches(row, at: name, in: parent)
        case .folder:
            let path = parent?.wirePath ?? ""
            return row.hasWritableFolderShape && row.id == id && row.name.utf8.elementsEqual(name.utf8)
                && row.parent.utf8.elementsEqual(path.utf8)
                && DropboxPublicationIntent.matchesName(row.wirePath, path + "/" + name)
        }
    }

    func matchesOriginal(_ row: DropboxEntry, in parent: DropboxPublicationFolder?) -> Bool {
        switch self {
        case .file(let file): file.matchesOriginal(row, in: parent)
        case .folder(let folder, _): folder.matches(row) && matches(row, at: name, in: parent)
        }
    }

    func agrees(_ row: DropboxEntry, with other: DropboxEntry) -> Bool {
        if isFolder {
            return row.hasWritableFolderShape && other.hasWritableFolderShape && row.id == other.id
                && row.wirePath.utf8.elementsEqual(other.wirePath.utf8) && row.name.utf8.elementsEqual(other.name.utf8)
        }
        return row.matchesFileVersion(other)
    }
}

extension DropboxClient {
    private struct RenameArgument: Encodable {
        let from_path: String
        let to_path: String
        let autorename = false
        let allow_ownership_transfer = false
    }

    private struct RenameReply: Decodable { let metadata: DropboxEntry.Wire }

    private struct RenameError: Decodable {
        struct Detail: Decodable {
            enum CodingKeys: String, CodingKey { case tag = ".tag" }
            let tag: String
        }
        struct Failure: Decodable {
            enum CodingKeys: String, CodingKey { case tag = ".tag", to }
            let tag: String
            let to: Detail?
        }
        let error: Failure
    }

    enum RelocationReplyState: Sendable { case accepted(DropboxEntry), occupied }

    func checkWritableFile(_ source: DropboxFileVersion, in folder: DropboxPublicationFolder? = nil) async throws {
        let path = (folder?.wirePath ?? "") + source.path
        guard let byName = try await observed(path, checkingExplicitMembers: true), source.matchesOriginal(byName, in: folder),
              let byID = try await observed(source.fileID, checkingExplicitMembers: true), source.matchesOriginal(byID, in: folder),
              byName.matchesFileVersion(byID) else { throw DropboxFailure.changed }
    }

    func checkRenameSource(_ source: DropboxRenameSource, in parent: DropboxPublicationFolder?) async throws {
        if case .file(let file) = source {
            try await checkWritableFile(file, in: parent)
            return
        }
        let original = (parent?.id ?? "") + "/" + source.name
        guard let byName = try await observed(original), source.matchesOriginal(byName, in: parent),
              let byID = try await observed(source.id), source.agrees(byName, with: byID) else { throw DropboxFailure.changed }
        if source.requiresEmptyFolder, try await !observesEmptyFolder(source.id) {
            throw DropboxFailure.renameRequiresEmptyFolder
        }
        guard let after = try await observed(source.id), source.agrees(after, with: byID) else { throw DropboxFailure.changed }
    }

    func submitRelocation(_ intent: DropboxPublicationIntent, source: DropboxRenameSource) async throws -> RelocationReplyState {
        guard allowsNewItems || personalFileAccess.allowsNewFiles, intent.account == account, intent.relocationSource == source,
              intent.kind == .rename || intent.kind == .move else { throw DropboxFailure.renameUnavailable }
        let body = try JSONEncoder().encode(RenameArgument(from_path: source.id, to_path: intent.destination))
        try Task.checkCancellation()
        let reply = try await request(.rename, body: body, maximum: 256 << 10)
        if reply.status == 409, let failure = try? JSONDecoder().decode(RenameError.self, from: reply.body),
           failure.error.tag == "to", failure.error.to?.tag == "conflict" { return .occupied }
        guard reply.status == 200 else { throw DropboxFailure.apiStatus(reply.status) }
        guard let answer = try? JSONDecoder().decode(RenameReply.self, from: reply.body),
              let accepted = DropboxEntry(answer.metadata, expecting: source.isFolder ? .folder : .file),
              source.matches(accepted, at: intent.name, in: intent.folder) else {
            throw DropboxFailure.changed
        }
        return .accepted(accepted)
    }

    func relocationState(_ intent: DropboxPublicationIntent, source: DropboxRenameSource, matching accepted: DropboxEntry? = nil)
        async throws -> DropboxPublicationState {
        guard intent.account == account, intent.relocationSource == source else { throw DropboxFailure.changed }
        let folder = intent.folder
        let from = intent.relocationFrom
        let isMove = intent.kind == .move
        func matchesParents() async throws -> Bool {
            let parents = (isMove ? [from, folder] : [folder]).compactMap { $0 }
            for parent in parents {
                guard let current = try await observed(parent.id), parent.matches(current) else { return false }
            }
            return true
        }
        guard try await matchesParents() else { return .folderUnconfirmed }
        let original = (from?.id ?? "") + "/" + source.name
        let explicit = !source.isFolder
        guard let byID = try await observed(source.id, checkingExplicitMembers: explicit) else { return .locationUnconfirmed }
        if source.matches(byID, at: intent.name, in: folder), !explicit || byID.hasExplicitSharedMembers == false,
           accepted.map({ source.agrees(byID, with: $0) }) ?? true {
            if source.requiresEmptyFolder, accepted != nil, try await !observesEmptyFolder(source.id) { return .locationUnconfirmed }
            guard let byName = try await observed(intent.destination, checkingExplicitMembers: explicit),
                  !explicit || byName.hasExplicitSharedMembers == false,
                  source.matches(byName, at: intent.name, in: folder), source.agrees(byName, with: byID),
                  try await observed(original) == nil else { return .locationUnconfirmed }
            guard try await matchesParents() else { return .folderUnconfirmed }
            return isMove ? source.movedState : source.renamedState
        }
        if accepted == nil, source.matchesOriginal(byID, in: from),
           let byName = try await observed(original, checkingExplicitMembers: explicit), source.matchesOriginal(byName, in: from),
           source.agrees(byName, with: byID) {
            guard try await matchesParents() else { return .folderUnconfirmed }
            return isMove ? .originalParentStillVisible : source.originalState
        }
        return .locationUnconfirmed
    }
}
