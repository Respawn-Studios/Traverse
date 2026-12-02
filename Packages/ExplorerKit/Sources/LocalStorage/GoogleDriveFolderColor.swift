import Foundation

@_spi(ApplicationOwnership)
public struct GoogleDriveFolderColor: Hashable, Sendable {
    public let rgb: UInt32
    public var hex: String { String(format: "#%06x", rgb) }

    init?(_ text: String) {
        guard text.utf8.count == 7, text.utf8.first == 35,
              text.utf8.dropFirst().allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }),
              let rgb = UInt32(text.dropFirst(), radix: 16) else { return nil }
        self.rgb = rgb
    }
}

struct GoogleDriveFolderColorRevision: Equatable, Sendable {
    let version: String
    let color: GoogleDriveFolderColor
}

@_spi(ApplicationOwnership)
public struct GoogleDriveFolderColorReview: Sendable, CustomReflectable {
    public let currentColor: GoogleDriveFolderColor
    public let palette: [GoogleDriveFolderColor]
    let revision: GoogleDriveFolderColorRevision
    let id: UUID
    let itemID: String
    let pageID: UUID
    let account: Data
    let generation: UUID

    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}
