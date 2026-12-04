import Foundation

public struct KoofrFolderLocation: Hashable, Sendable, CustomReflectable {
    public let connectionID: UUID
    public let folderNames: [String]

    public init(connectionID: UUID, folderNames: [String]) {
        self.connectionID = connectionID
        self.folderNames = folderNames
    }

    public var name: String { folderNames.last ?? "Koofr API" }
    public var parent: Self? {
        guard !folderNames.isEmpty else { return nil }
        return .init(connectionID: connectionID, folderNames: Array(folderNames.dropLast()))
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.connectionID == rhs.connectionID && lhs.folderNames.elementsEqual(rhs.folderNames) {
            $0.utf8.elementsEqual($1.utf8)
        }
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(connectionID)
        hasher.combine(folderNames.count)
        for name in folderNames { hasher.combine(Data(name.utf8)) }
    }

    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}
