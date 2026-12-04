import Foundation

public struct PCloudFolderLocation: Hashable, Sendable, CustomReflectable {
    public struct Directory: Hashable, Sendable {
        public let id: UInt64
        public let name: String

        public init(id: UInt64, name: String) {
            self.id = id
            self.name = name
        }

        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.id == rhs.id && lhs.name.utf8.elementsEqual(rhs.name.utf8)
        }

        public func hash(into hasher: inout Hasher) {
            hasher.combine(id)
            hasher.combine(Data(name.utf8))
        }
    }

    public let connectionID: UUID
    public let trail: [Directory]

    public init(connectionID: UUID, trail: [Directory]) {
        self.connectionID = connectionID
        self.trail = trail
    }

    public var isRoot: Bool { trail.count == 1 }
    public var name: String { isRoot ? "pCloud" : trail.last?.name ?? "pCloud" }
    public var parent: Self? {
        guard trail.count > 1 else { return nil }
        return .init(connectionID: connectionID, trail: Array(trail.dropLast()))
    }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}
