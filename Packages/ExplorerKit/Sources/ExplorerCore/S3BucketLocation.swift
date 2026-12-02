import Foundation

public enum S3ObjectStorageService: CaseIterable, Hashable, Sendable {
    case compatible, amazon, cloudflare, backblaze, wasabi, digitalOcean, hetzner, scaleway

    public var name: String {
        switch self {
        case .compatible: "S3-compatible Server"
        case .amazon: "Amazon S3"
        case .cloudflare: "Cloudflare R2"
        case .backblaze: "Backblaze B2"
        case .wasabi: "Wasabi"
        case .digitalOcean: "DigitalOcean Spaces"
        case .hetzner: "Hetzner Object Storage"
        case .scaleway: "Scaleway Object Storage"
        }
    }

    public var usesCustomEndpoint: Bool { self == .compatible || self == .cloudflare }
}

/// One browser visit within an explicitly connected object storage prefix.
public struct S3BucketLocation: Hashable, Sendable, CustomStringConvertible, CustomReflectable {
    public let connectionID: UUID
    public let bucketName: String
    public let service: S3ObjectStorageService
    public let nameSearch: String?
    private let pathBytes: [Data]

    package init(connectionID: UUID, bucketName: String, service: S3ObjectStorageService, components: [String], nameSearch: String? = nil) {
        self.connectionID = connectionID
        self.bucketName = bucketName
        self.service = service
        self.nameSearch = nameSearch
        pathBytes = components.map { Data($0.utf8) }
    }

    package var components: [String] { pathBytes.map { String(decoding: $0, as: UTF8.self) } }
    public var isRoot: Bool { pathBytes.isEmpty && nameSearch == nil }
    public var name: String {
        nameSearch.map { "Name Search: \($0)" } ?? pathBytes.last.map { String(decoding: $0, as: UTF8.self) } ?? bucketName
    }
    public var description: String { "<S3 bucket prefix>" }
    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }
}
