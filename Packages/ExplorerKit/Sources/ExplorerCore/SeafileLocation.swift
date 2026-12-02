import Foundation

/// In-memory navigation for one authenticated installation and owned library.
public struct SeafileLocation: Hashable, Sendable, CustomStringConvertible, CustomReflectable {
    package static let maximumDirectoryDepth = 12

    package struct Library: Hashable, Sendable {
        package let id: String
        package let name: String
        package init(id: String, name: String) { self.id = id; self.name = name }

        package static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.id == rhs.id && lhs.name.utf8.elementsEqual(rhs.name.utf8)
        }

        package func hash(into hasher: inout Hasher) { hasher.combine(id); hasher.combine(Data(name.utf8)) }
    }

    package struct Directory: Hashable, Sendable {
        package let name: String
        package let version: String
        package init(name: String, version: String) { self.name = name; self.version = version }

        package static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.version == rhs.version && lhs.name.utf8.elementsEqual(rhs.name.utf8)
        }

        package func hash(into hasher: inout Hasher) { hasher.combine(version); hasher.combine(Data(name.utf8)) }
    }

    public let connectionID: UUID
    public var isRoot: Bool { library == nil }
    public var name: String { nameSearch == nil ? directories.last?.name ?? library?.name ?? "Seafile" : "Name Search" }
    public var description: String { "<Seafile location>" }
    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }
    public let nameSearch: String?
    package let library: Library?
    package let directories: [Directory]

    @_spi(ApplicationOwnership)
    public func matchesNamedFolder(_ other: Self) -> Bool {
        nameSearch == nil && other.nameSearch == nil && connectionID == other.connectionID && library == other.library
            && directories.count == other.directories.count
            && zip(directories, other.directories).allSatisfy { $0.name.utf8.elementsEqual($1.name.utf8) }
    }

    package init(connectionID: UUID, library: Library? = nil, directories: [Directory] = [], nameSearch: String? = nil) {
        self.connectionID = connectionID
        self.library = library
        self.directories = directories
        self.nameSearch = nameSearch
    }
}
