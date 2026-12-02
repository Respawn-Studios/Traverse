import Foundation

/// Exact directory identities from one explicit Cloud Folder visit. Carries
/// no bookmark, downloadable item, or write authority.
public struct CloudSearchFolder: Sendable {
    public let directory: URL
    private let root: URL
    private let rootIdentity: ListedEntryIdentity
    private let directoryIdentity: ListedEntryIdentity

    package init(directory: URL, identity: ListedEntryIdentity, root: URL, rootIdentity: ListedEntryIdentity) {
        self.directory = directory
        self.root = root
        self.rootIdentity = rootIdentity
        self.directoryIdentity = identity
    }

    package func identity(at url: URL) -> ListedEntryIdentity? {
        if url.path.utf8.elementsEqual(root.path.utf8) { return rootIdentity }
        return url.path.utf8.elementsEqual(directory.path.utf8) ? directoryIdentity : nil
    }

    package func contains(_ url: URL) -> Bool {
        url.path.utf8.elementsEqual(root.path.utf8) || url.path.utf8.starts(with: (root.path + "/").utf8)
    }
}
