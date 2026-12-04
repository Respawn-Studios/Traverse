import Foundation

public struct KDriveFolderLocation: Hashable, Sendable, CustomReflectable {
    public struct Directory: Hashable, Sendable {
        public let id: Int64
        public let name: String
        public let parentID: Int64?
        public let visibility: String

        public init(id: Int64, name: String, parentID: Int64?, visibility: String) {
            self.id = id
            self.name = name
            self.parentID = parentID
            self.visibility = visibility
        }

        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.id == rhs.id && lhs.parentID == rhs.parentID && lhs.visibility == rhs.visibility
                && lhs.name.utf8.elementsEqual(rhs.name.utf8)
        }

        public func hash(into hasher: inout Hasher) {
            hasher.combine(id)
            hasher.combine(parentID)
            hasher.combine(visibility)
            hasher.combine(Data(name.utf8))
        }
    }

    public let connectionID: UUID
    public let driveName: String
    public let trail: [Directory]

    public init(connectionID: UUID, driveName: String, trail: [Directory]) {
        self.connectionID = connectionID
        self.driveName = driveName
        self.trail = trail
    }

    public var name: String { trail.count > 1 ? trail.last?.name ?? driveName : driveName }
    public var parent: Self? {
        guard trail.count > 1 else { return nil }
        return .init(connectionID: connectionID, driveName: driveName, trail: Array(trail.dropLast()))
    }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}
