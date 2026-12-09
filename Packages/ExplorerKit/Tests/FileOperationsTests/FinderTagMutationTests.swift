import ExplorerCore
import FileOperations
import Foundation
import Testing

@Suite("FinderTagMutation")
struct FinderTagMutationTests {
    private func makeDisposableRoot() throws -> URL {
        let package = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let base = package.appendingPathComponent(".build/tag-fixtures", isDirectory: true)
        let root = base.appendingPathComponent("mutation-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @Test("Round-trips standard and custom colored Finder tags via _kMDItemUserTags")
    func roundTripStandardAndCustomTags() throws {
        let root = try makeDisposableRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let file = root.appendingPathComponent("report.txt")
        try Data("hello".utf8).write(to: file)

        let tags = [
            FinderTagItem(name: "Red", colorIndex: 6),
            FinderTagItem(name: "Client X", colorIndex: 4),
            FinderTagItem(name: "red", colorIndex: 6), // case-insensitive dedupe
        ]
        try LocalMetadataMutation.setFinderTagItems(tags, at: file)

        let readBack = LocalMetadataMutation.readFinderTagItems(at: file)
        #expect(readBack.count == 2)
        #expect(readBack[0] == FinderTagItem(name: "Red", colorIndex: 6))
        #expect(readBack[1] == FinderTagItem(name: "Client X", colorIndex: 4))

        // Clearing removes the extended attribute cleanly.
        try LocalMetadataMutation.setFinderTagItems([], at: file)
        #expect(LocalMetadataMutation.readFinderTagItems(at: file).isEmpty)
        #expect(LocalMetadataMutation.readFinderTags(at: file).isEmpty)
    }

    @Test("Refuses to mutate tags through a symbolic link")
    func refusesSymlinkTagMutation() throws {
        let root = try makeDisposableRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let target = root.appendingPathComponent("real.txt")
        let link = root.appendingPathComponent("link.txt")
        try Data("target".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        #expect(throws: LocalMetadataMutation.Failure.symbolicLinkUnsupported) {
            try LocalMetadataMutation.setFinderTagItems([FinderTagItem(name: "Blue", colorIndex: 4)], at: link)
        }
        #expect(LocalMetadataMutation.readFinderTagItems(at: target).isEmpty)
    }
}
