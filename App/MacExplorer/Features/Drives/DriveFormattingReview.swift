import Foundation
import LocalStorage

struct DriveFormattingReview: Identifiable {
    struct Impact: Equatable {
        let descendants: [DriveTopologyNode]
        let graphHasGaps: Bool

        init(node: DriveTopologyNode, in snapshot: DriveTopologySnapshot) {
            descendants = snapshot.subtree(at: node.id).dropFirst().sorted { $0.id < $1.id }
            graphHasGaps = snapshot.hasUnresolvedRelationships
        }

        var volumes: [DriveTopologyNode] {
            descendants.filter { $0.kind == .volume }.sorted {
                let comparison = $0.name.localizedStandardCompare($1.name)
                return comparison == .orderedSame ? $0.id < $1.id : comparison == .orderedAscending
            }
        }
    }

    let id = UUID()
    let node: DriveTopologyNode
    let root: DriveTopologyNode
    let protection: String?
    let impact: Impact

    var identifier: String? {
        node.deviceName.wholeMatch(of: /disk[0-9]+(?:s[0-9]+)*/) == nil ? nil : node.deviceName
    }

    var scope: String {
        switch node.kind {
        case .device: "Whole device"
        case .partition: "Partition"
        case .apfsContainer: "APFS container"
        case .volume: "Volume"
        case .unresolved: "Unresolved storage"
        }
    }

    var fileSystem: String {
        switch node.fields.fileSystem?.lowercased() {
        case "apfs": "APFS"
        case "exfat": "ExFAT"
        case "msdos": "MS-DOS (FAT)"
        case "hfs": "Mac OS Extended"
        case nil: "Not reported"
        default: node.fields.fileSystem ?? "Not reported"
        }
    }

    var partitionScheme: String {
        switch root.fields.partitionScheme {
        case .guid: "GUID Partition Map"
        case .masterBootRecord: "Master Boot Record"
        case .apple: "Apple Partition Map"
        case nil: "Not reported"
        }
    }
}
