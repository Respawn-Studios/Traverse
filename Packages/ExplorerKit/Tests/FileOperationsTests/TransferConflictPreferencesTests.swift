@testable import FileOperations
import Foundation
import Testing

@Suite("TransferConflictPreferencesTests")
struct TransferConflictPreferencesTests {
    private func makeFileConflict(
        srcDate: Date?,
        dstDate: Date?,
        protected: Bool = false
    ) -> TransferConflict {
        var c = TransferConflict(
            id: UUID(),
            source: URL(fileURLWithPath: "/tmp/src/file.txt"),
            destination: URL(fileURLWithPath: "/tmp/dst/file.txt"),
            canMerge: false
        )
        c.kind = .regularFiles
        c.sourceModifiedAt = srcDate
        c.destinationModifiedAt = dstDate
        c.sourceSize = 128
        c.destinationSize = 64
        c.destinationHistoryProtected = protected
        return c
    }

    private func makeFolderConflict(canMerge: Bool = true) -> TransferConflict {
        var c = TransferConflict(
            id: UUID(),
            source: URL(fileURLWithPath: "/tmp/src/Folder", isDirectory: true),
            destination: URL(fileURLWithPath: "/tmp/dst/Folder", isDirectory: true),
            canMerge: canMerge
        )
        c.kind = .folders
        return c
    }

    @Test func replaceIfNewerUsesTimestampsAndFallsBackToAskWhenUncertain() {
        let older = Date(timeIntervalSince1970: 1_700_000_000)
        let newer = Date(timeIntervalSince1970: 1_700_000_500)

        let cNewer = makeFileConflict(srcDate: newer, dstDate: older)
        let cOlder = makeFileConflict(srcDate: older, dstDate: newer)
        let cEqual = makeFileConflict(srcDate: older, dstDate: older)
        let cUnknown = makeFileConflict(srcDate: nil, dstDate: older)
        let cProtected = makeFileConflict(srcDate: newer, dstDate: older, protected: true)

        let prefs = TransferConflictPreferences(files: .replaceIfNewer, folders: .ask)
        let result = prefs.choices(for: [cNewer, cOlder, cEqual, cUnknown, cProtected])

        #expect(result.automatic[cNewer.id] == .replace)
        #expect(result.automatic[cOlder.id] == .skip)
        #expect(result.automatic[cEqual.id] == .skip)
        #expect(result.asking.map(\.id) == [cUnknown.id, cProtected.id])
    }

    @Test func replaceAndMergeRespectCanReplaceAndCanMerge() {
        let cNormal = makeFileConflict(srcDate: nil, dstDate: nil)
        let cProtected = makeFileConflict(srcDate: nil, dstDate: nil, protected: true)
        let cMergeableFolder = makeFolderConflict(canMerge: true)
        let cNonMergeableFolder = makeFolderConflict(canMerge: false)

        let prefs = TransferConflictPreferences(files: .replace, folders: .merge)
        let result = prefs.choices(for: [cNormal, cProtected, cMergeableFolder, cNonMergeableFolder])

        #expect(result.automatic[cNormal.id] == .replace)
        #expect(result.automatic[cMergeableFolder.id] == .merge)
        #expect(result.asking.map(\.id) == [cProtected.id, cNonMergeableFolder.id])
    }
}
