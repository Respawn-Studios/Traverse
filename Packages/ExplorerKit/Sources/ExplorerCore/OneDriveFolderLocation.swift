import Foundation

/// A checked route within a live OneDrive Personal connection.
public struct OneDriveFolderLocation: Hashable, Sendable, CustomStringConvertible, CustomReflectable {
    package struct Segment: Hashable, Sendable {
        package let id: String
        package let name: String

        package init(id: String, name: String) {
            self.id = id
            self.name = name
        }
    }

    public let connectionID: UUID
    package let segments: [Segment]
    public let nameSearch: String?

    package init(connectionID: UUID, segments: [Segment], nameSearch: String? = nil) {
        self.connectionID = connectionID
        self.segments = segments
        self.nameSearch = nameSearch
    }

    public var name: String { nameSearch.map { "Name Search: \($0)" } ?? (segments.last?.name ?? "OneDrive") }
    public var isRoot: Bool { segments.isEmpty && nameSearch == nil }
    public var description: String { "<OneDrive folder>" }
    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }
}
