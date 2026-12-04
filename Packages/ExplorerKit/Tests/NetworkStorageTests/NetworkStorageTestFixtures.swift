import Foundation
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import LocalStorage

enum LocalStorageTestFixtures {
    static func directory() throws -> URL {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let base = repo.appendingPathComponent(".build/test-fixtures", isDirectory: true)
        guard base.resolvingSymlinksInPath().path == base.path else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        try FileManager().createDirectory(at: base, withIntermediateDirectories: true,
                                         attributes: [.posixPermissions: 0o700])
        let root = base.appendingPathComponent("network-storage-" + UUID().uuidString, isDirectory: true)
        try FileManager().createDirectory(at: root, withIntermediateDirectories: false,
                                         attributes: [.posixPermissions: 0o700])
        return root
    }
}
