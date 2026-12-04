import ExplorerCore
import FileOperations
import Foundation
import LocalStorage

extension LocalFileSystem {
    /// The browser coalesces these stat-only probes to the latest visit. Git
    /// itself is launched only for a separately requested revision read.
    public func locateGitRepository(at directory: URL, within scope: URL? = nil,
                                    retaining lifetime: (any Sendable)? = nil) async throws -> GitRepositoryLocation? {
        try await enqueueRead(retaining: lifetime, didDrain: {}) { cancellation in
            try GitRepositoryLocation.find(at: directory, within: scope, check: cancellation.check)
        }
    }

    public func locateGitCheckout(at directory: URL, within scope: URL? = nil,
                                  retaining lifetime: (any Sendable)? = nil) async throws -> GitCheckoutObservation? {
        try await enqueueRead(retaining: lifetime, didDrain: {}) { cancellation in
            try DatalessFilePolicy.withoutMaterialization {
                guard let location = try GitRepositoryLocation.find(at: directory, within: scope, check: cancellation.check) else { return nil }
                let anchors = try location.openAnchors(check: cancellation.check)
                let head = try? GitWorktree.readHead(anchors.metadata, check: cancellation.check)
                try anchors.validate(check: cancellation.check)
                return .init(location: location, head: head)
            }
        }
    }

    public func readGitWorktrees(in location: GitRepositoryLocation, allowedRoots: [URL]? = nil,
                                 retaining lifetime: (any Sendable)? = nil) async throws -> GitWorktreeListing {
        try await comparisonRead(retaining: lifetime) { cancellation in
            try GitWorktree.list(from: location, allowedRoots: allowedRoots, check: cancellation.check)
        }
    }

    public func verifyGitWorktree(_ worktree: GitWorktree, in location: GitRepositoryLocation, matching folder: GitSnapshotPath? = nil,
                                  allowedRoots: [URL]? = nil,
                                  retaining lifetime: (any Sendable)? = nil) async throws -> URL {
        try await comparisonRead(retaining: lifetime) { cancellation in
            try worktree.validate(from: location, matching: folder, allowedRoots: allowedRoots, check: cancellation.check)
        }
    }

    public func inspectGitWorktreeFile(_ path: GitSnapshotPath, in worktree: GitWorktree, from location: GitRepositoryLocation,
                                       allowedRoots: [URL]? = nil, readingText: Bool = false,
                                       retaining lifetime: (any Sendable)? = nil) async throws -> GitWorktreeFile {
        try await comparisonRead(retaining: lifetime) { cancellation in
            try worktree.file(at: path, from: location, allowedRoots: allowedRoots, readingText: readingText, check: cancellation.check)
        }
    }

    /// Reads the other local branch tips without constructing a private Git object view.
    public func gitComparisonBranches(in location: GitRepositoryLocation,
                                      retaining lifetime: (any Sendable)? = nil) async throws -> [GitRevisionReference] {
        try await comparisonRead(retaining: lifetime) { cancellation in
            try DatalessFilePolicy.withoutMaterialization {
                let files = try GitRepositoryFiles(location: location, localBranchesOnly: true, check: cancellation.check)
                guard let current = files.headName else { return files.references }
                return files.references.filter { !$0.name.utf8.elementsEqual(current.utf8) }
            }
        }
    }

    public func gitRevisionCatalog(in location: GitRepositoryLocation, pairedWith peer: GitRepositoryLocation? = nil, scratch: URL,
                                   retaining lifetime: (any Sendable)? = nil) async throws -> GitRevisionCatalog {
        if let peer, !location.canCompareCheckedOutRevisions(with: peer) { throw GitInspectionFailure.changed }
        return try await inspectGit(location, scratch: scratch, retaining: lifetime) { view, cancellation in
            try view.catalog(pairedWith: peer, check: cancellation.check)
        }
    }

    public func compareGitRevisions(in location: GitRepositoryLocation, left: GitRevisionSelection,
                                    right: GitRevisionSelection, basis: GitTreeComparison.Basis = .selectedRevisions,
                                    wholeRepository: Bool = false, scratch: URL,
                                    retaining lifetime: (any Sendable)? = nil) async throws -> GitTreeComparison {
        try await inspectGit(location, scratch: scratch, retaining: lifetime) { view, cancellation in
            try view.compare(left: left, right: right, basis: basis, relativeFolder: wholeRepository ? "" : location.relativeFolder,
                             check: cancellation.check)
        }
    }

    public func compareGitIndex(in location: GitRepositoryLocation, against revision: GitRevisionSelection? = nil,
                                wholeRepository: Bool = false, scratch: URL,
                                retaining lifetime: (any Sendable)? = nil) async throws -> GitStagedComparison {
        try await inspectGit(location, scratch: scratch, retaining: lifetime) { view, cancellation in
            try view.stagedComparison(relativeFolder: wholeRepository ? "" : location.relativeFolder,
                against: revision, check: cancellation.check)
        }
    }

    public func openGitFileHistory(in location: GitRepositoryLocation, path: GitSnapshotPath,
                                   from revision: GitRevisionSelection = .head, scratch: URL,
                                   retaining lifetime: (any Sendable)? = nil) async throws -> (GitRevisionCatalog, GitFileHistory) {
        try await inspectGit(location, scratch: scratch, retaining: lifetime) { view, cancellation in
            let catalog = try view.catalog(check: cancellation.check)
            let history = try view.history(of: path, from: revision, check: cancellation.check)
            return (catalog, history)
        }
    }

    public func gitFileHistory(in location: GitRepositoryLocation, path: GitSnapshotPath, from revision: GitRevisionSelection,
                               scratch: URL, retaining lifetime: (any Sendable)? = nil) async throws -> GitFileHistory {
        try await inspectGit(location, scratch: scratch, retaining: lifetime) { view, cancellation in
            try view.history(of: path, from: revision, check: cancellation.check)
        }
    }

    public func gitFileVersion(in location: GitRepositoryLocation, path: GitSnapshotPath, at revision: GitRevisionSelection,
                               scratch: URL, retaining lifetime: (any Sendable)? = nil) async throws -> GitFileVersion {
        try await inspectGit(location, scratch: scratch, retaining: lifetime) { view, _ in
            try view.fileVersion(of: path, at: revision)
        }
    }

    public func readGitFileVersion(in location: GitRepositoryLocation, path: GitSnapshotPath, at revision: GitRevisionSelection,
                                  scratch: URL, retaining lifetime: (any Sendable)? = nil) async throws -> (GitFileVersion, TextDocumentValue?) {
        try await inspectGit(location, scratch: scratch, retaining: lifetime) { view, cancellation in
            let version = try view.fileVersion(of: path, at: revision)
            try cancellation.check()
            guard case .member(let member) = version.state, member.isTextCandidate else { return (version, nil) }
            return (version, try view.text(member))
        }
    }

    public func readGitText(in location: GitRepositoryLocation, member: GitSnapshotMember,
                            scratch: URL, retaining lifetime: (any Sendable)? = nil) async throws -> TextDocumentValue {
        try await inspectGit(location, scratch: scratch, retaining: lifetime) { view, _ in try view.text(member) }
    }

    public func gitLineOrigin(in location: GitRepositoryLocation, member: GitSnapshotMember, at commit: GitObjectID,
                              line: Int, scratch: URL, retaining lifetime: (any Sendable)? = nil) async throws -> GitLineOrigin {
        try await inspectGit(location, scratch: scratch, retaining: lifetime) { view, _ in
            try view.lineOrigin(of: member, at: commit, line: line)
        }
    }

    /// Keep the HEAD version and its origin within one isolated Git read. The
    /// caller may map an independently held buffer to the exact committed text.
    public func gitHEADLineOrigin(in location: GitRepositoryLocation, path: GitSnapshotPath, scratch: URL,
                                  retaining lifetime: (any Sendable)? = nil,
                                  matchingLine: @escaping @Sendable (TextDocumentValue, @Sendable () -> Bool) throws -> Int)
        async throws -> (version: GitFileVersion, line: Int, origin: GitLineOrigin)? {
        try await inspectGit(location, scratch: scratch, retaining: lifetime) { view, cancellation in
            try view.headLineOrigin(of: path) { text in
                let line = try matchingLine(text, { (try? cancellation.check()) == nil })
                try cancellation.check()
                return line
            }
        }
    }

    public func gitIndexSummary(in location: GitRepositoryLocation, scratch: URL,
                                retaining lifetime: (any Sendable)? = nil) async throws -> GitIndexSummary {
        try await inspectGit(location, scratch: scratch, retaining: lifetime, metadataOnly: true) { view, cancellation in
            try view.indexSummary(check: cancellation.check)
        }
    }

    public func gitFileStatuses(in location: GitRepositoryLocation, urls: [URL], inspectWorkingBytes: Bool = false, scratch: URL,
                                retaining lifetime: (any Sendable)? = nil) async throws -> [GitFileStatus] {
        let paths = urls.compactMap { location.filePath(for: $0) }
        guard paths.count == urls.count else { throw GitInspectionFailure.unsupportedRepository }
        return try await inspectGit(location, scratch: scratch, retaining: lifetime,
                                    metadataOnly: !inspectWorkingBytes) { view, cancellation in
            try view.fileStatus(paths: paths, inspectWorkingBytes: inspectWorkingBytes, check: cancellation.check)
        }
    }

    public func readGitIndexText(in location: GitRepositoryLocation, url: URL, scratch: URL,
                                 retaining lifetime: (any Sendable)? = nil) async throws -> TextDocumentValue {
        guard let path = location.filePath(for: url) else { throw GitInspectionFailure.unsupportedRepository }
        return try await inspectGit(location, scratch: scratch, retaining: lifetime) { view, cancellation in
            try view.indexText(path, check: cancellation.check)
        }
    }

    public func prepareGitIndexEdit(_ action: GitIndexEditAction, path: GitSnapshotPath,
                                    in location: GitRepositoryLocation, scratch: URL,
                                    matchingSavedText: LocalTextReadToken? = nil,
                                    retaining lifetime: (any Sendable)? = nil) async throws -> GitIndexEditPlan {
        try await inspectGit(location, scratch: scratch, retaining: lifetime) { view, cancellation in
            try view.prepareIndexEdit(action, path: path, location: location, matchingSavedText: matchingSavedText,
                check: cancellation.check)
        }
    }

    public func applyGitIndexEdit(_ plan: GitIndexEditPlan, scratch: URL,
                                  retaining lifetime: (any Sendable)? = nil) async throws {
        try await comparisonRead(retaining: lifetime, checkAfterWork: false) { cancellation in
            try DatalessFilePolicy.withoutMaterialization {
                let view = try GitReadView(location: plan.location, scratch: scratch, check: cancellation.check)
                try view.applyIndexEdit(plan, check: cancellation.check)
            }
        }
    }

    public func readGitWorkingText(in location: GitRepositoryLocation, url: URL,
                                   retaining lifetime: (any Sendable)? = nil) async throws -> TextDocumentValue {
        guard location.filePath(for: url) != nil else { throw GitInspectionFailure.unsupportedRepository }
        return try await comparisonRead(retaining: lifetime) { cancellation in
            try DatalessFilePolicy.withoutMaterialization {
                let anchors = try location.openAnchors(check: cancellation.check)
                let bytes = try LocalTextComparisonRead.fileBytes(at: url, within: anchors.root,
                    maximumBytes: TextDocumentValue.maximumBytes, checkCancellation: cancellation.check)
                try anchors.validate(check: cancellation.check)
                return try TextDocumentValue.original(bytes)
            }
        }
    }

    public func gitFileVersions(in location: GitRepositoryLocation, path: GitSnapshotPath, left: GitRevisionSelection,
                                right: GitRevisionSelection, scratch: URL,
                                retaining lifetime: (any Sendable)? = nil) async throws -> (GitFileVersion, GitFileVersion) {
        try await inspectGit(location, scratch: scratch, retaining: lifetime) { view, cancellation in
            let first = try view.fileVersion(of: path, at: left)
            try cancellation.check()
            return (first, try view.fileVersion(of: path, at: right))
        }
    }

    public func readGitCommitRange(in location: GitRepositoryLocation, left: GitObjectID, right: GitObjectID, scratch: URL,
                                   retaining lifetime: (any Sendable)? = nil) async throws -> GitCommitRange {
        try await inspectGit(location, scratch: scratch, retaining: lifetime) { view, cancellation in
            try view.commitRange(left: left, right: right, check: cancellation.check)
        }
    }

    public func readGitFolderHistory(in location: GitRepositoryLocation, from revision: GitRevisionSelection,
                                     wholeRepository: Bool, scratch: URL,
                                     retaining lifetime: (any Sendable)? = nil) async throws -> GitFolderHistory {
        try await inspectGit(location, scratch: scratch, retaining: lifetime) { view, cancellation in
            try view.folderHistory(from: revision, relativeFolder: wholeRepository ? "" : location.relativeFolder,
                                   check: cancellation.check)
        }
    }

    public func readGitCommitChanges(in location: GitRepositoryLocation, commit: GitRangeCommit, parent: GitObjectID?,
                                     wholeRepository: Bool, scratch: URL,
                                     retaining lifetime: (any Sendable)? = nil) async throws -> GitCommitChanges {
        try await inspectGit(location, scratch: scratch, retaining: lifetime) { view, cancellation in
            try view.commitChanges(commit, against: parent, relativeFolder: wholeRepository ? "" : location.relativeFolder,
                check: cancellation.check)
        }
    }

    public func readGitFirstParentChanges(in location: GitRepositoryLocation, commit: GitObjectID, scratch: URL,
                                          retaining lifetime: (any Sendable)? = nil) async throws -> GitCommitChanges {
        try await inspectGit(location, scratch: scratch, retaining: lifetime) { view, cancellation in
            try view.firstParentChanges(in: commit, check: cancellation.check)
        }
    }

    public func readGitFolders(in location: GitRepositoryLocation, left: GitObjectID, right: GitObjectID,
                               at path: GitSnapshotPath?, scratch: URL,
                               retaining lifetime: (any Sendable)? = nil) async throws -> GitRevisionFolders {
        try await inspectGit(location, scratch: scratch, retaining: lifetime) { view, cancellation in
            try view.folders(left: left, right: right, at: path, check: cancellation.check)
        }
    }

    public func readGitWorkingFolder(in location: GitRepositoryLocation, at path: GitSnapshotPath?,
                                     revision: GitRevisionSelection, showHidden: Bool, scratch: URL,
                                     retaining lifetime: (any Sendable)? = nil) async throws -> GitWorkingFolder {
        try await readGitWorkingFolder(in: location, at: path, baseline: .revision(revision), showHidden: showHidden,
            scratch: scratch, retaining: lifetime)
    }

    public func readGitWorkingFolder(in location: GitRepositoryLocation, at path: GitSnapshotPath?,
                                     baseline: GitWorkingFolder.Baseline, showHidden: Bool, scratch: URL,
                                     retaining lifetime: (any Sendable)? = nil) async throws -> GitWorkingFolder {
        try await inspectGit(location, scratch: scratch, retaining: lifetime) { view, cancellation in
            try view.workingFolder(location: location, at: path, baseline: baseline, showHidden: showHidden, check: cancellation.check)
        }
    }

    public func readGitWorkingFolderText(_ selection: GitWorkingFolder.TextSelection, scratch: URL,
                                         retaining lifetime: (any Sendable)? = nil) async throws -> TextComparisonDocuments {
        try await inspectGit(selection.location, scratch: scratch, retaining: lifetime) { view, cancellation in
            try view.workingComparison(selection, check: cancellation.check)
        }
    }

    public func readGitWorkingFolderReference(_ selection: GitWorkingFolder.TextSelection, scratch: URL,
                                              retaining lifetime: (any Sendable)? = nil) async throws -> TextDocumentValue {
        try await inspectGit(selection.location, scratch: scratch, retaining: lifetime) { view, _ in
            try view.workingReference(selection)
        }
    }

    public func checkGitWorkingFolderContents(_ folder: GitWorkingFolder,
                                              retaining lifetime: (any Sendable)? = nil) async throws -> GitWorkingFolder.ContentReview {
        try await comparisonRead(retaining: lifetime) { cancellation in
            try DatalessFilePolicy.withoutMaterialization { try folder.checkContents(check: cancellation.check) }
        }
    }

    public func readGitTextComparison(in location: GitRepositoryLocation, left: GitSnapshotMember?,
                                      right: GitSnapshotMember?, scratch: URL,
                                      retaining lifetime: (any Sendable)? = nil) async throws -> TextComparisonDocuments {
        try await inspectGit(location, scratch: scratch, retaining: lifetime) { view, cancellation in
            let first = try view.text(left)
            try cancellation.check()
            return .init(left: first, right: try view.text(right))
        }
    }

    private func inspectGit<Value: Sendable>(_ location: GitRepositoryLocation, scratch: URL,
        retaining lifetime: (any Sendable)?, metadataOnly: Bool = false,
        _ read: @escaping @Sendable (GitReadView, ReadCancellation) throws -> Value) async throws -> Value {
        let inspect: @Sendable (ReadCancellation) throws -> Value = { cancellation in
            try DatalessFilePolicy.withoutMaterialization {
                let view = try GitReadView(location: location, scratch: scratch, check: cancellation.check)
                return try read(view, cancellation)
            }
        }
        // Browser badges read the index and folder metadata. They use the
        // bounded location queue while an explicit comparison owns its slot.
        if metadataOnly { return try await locationRead(retaining: lifetime, inspect) }
        return try await comparisonRead(retaining: lifetime, inspect)
    }

}
