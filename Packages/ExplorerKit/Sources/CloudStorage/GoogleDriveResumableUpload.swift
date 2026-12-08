import CryptoKit
import Foundation

/// Only the opaque upload session returned by Drive's new-file endpoint can
/// receive chunks. The URI stays in memory and is never an activity record.
struct GoogleDriveResumableUpload: Sendable {
    static let maximumChunkBytes = 2 << 20
    static let responseBytes = 4 << 10
    static let path = "/upload/drive/v3/files"
    private static let host = "www.googleapis.com"
    private let url: URL

    static func start(metadata: Data, length: Int) throws -> URLRequest {
        guard (GoogleDriveLocalUpload.maximumBytes + 1...GoogleDriveLocalUpload.maximumSingleFileBytes).contains(length)
        else { throw GoogleDriveFailure.responseLimit }
        var location = URLComponents()
        location.scheme = "https"
        location.host = host
        location.path = path
        location.queryItems = [
            .init(name: "uploadType", value: "resumable"), .init(name: "fields", value: "id"),
            .init(name: "useContentAsIndexableText", value: "false"),
        ]
        guard let url = location.url else { throw GoogleDriveFailure.serviceUnavailable }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = metadata
        request.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        request.setValue(String(metadata.count), forHTTPHeaderField: "Content-Length")
        request.setValue("application/octet-stream", forHTTPHeaderField: "X-Upload-Content-Type")
        request.setValue(String(length), forHTTPHeaderField: "X-Upload-Content-Length")
        return request
    }

    init(started reply: GoogleDriveHTTPTransport.Response) throws {
        guard reply.status == 200, reply.body.isEmpty, reply.range == nil,
              let presented = reply.location, (1...2_048).contains(presented.utf8.count),
              presented.utf8.allSatisfy({ (33...126).contains($0) }),
              let target = URL(string: presented), target.absoluteString == presented,
              Self.currentUploadURL(target) else { throw GoogleDriveFailure.copyNeedsReview }
        url = target
    }

    static func permitsRequest(_ request: URLRequest) -> Bool {
        guard let url = request.url, let parts = endpoint(url) else { return false }
        switch request.httpMethod {
        case "POST":
            return parts.queryItems == [
                .init(name: "uploadType", value: "resumable"), .init(name: "fields", value: "id"),
                .init(name: "useContentAsIndexableText", value: "false"),
            ]
        case "PUT": return currentUploadURL(url)
        default: return false
        }
    }

    private static func endpoint(_ url: URL) -> URLComponents? {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == "https", parts.host == host, parts.port == nil,
              parts.user == nil, parts.password == nil, parts.fragment == nil, parts.percentEncodedPath == path else { return nil }
        return parts
    }

    private static func currentUploadURL(_ url: URL) -> Bool {
        guard let items = endpoint(url)?.percentEncodedQueryItems, Set(items.map(\.name)).count == items.count,
              let id = items.first(where: { $0.name == "upload_id" })?.value, (1...2_048).contains(id.utf8.count),
              id.utf8.allSatisfy({ (33...126).contains($0) }) else { return false }
        return items.allSatisfy { item in
            switch item.name {
            case "upload_id": true
            case "uploadType", "upload_protocol": item.value == "resumable"
            case "fields": item.value == "id" || item.value?.contains("id") == true
            case "useContentAsIndexableText": item.value == "false"
            case "supportsAllDrives": item.value == "true" || item.value == "false"
            default: false
            }
        }
    }

    func put(_ bytes: Data, range: Range<Int>, total: Int) throws -> URLRequest {
        guard range.lowerBound >= 0, range.upperBound <= total, (1...Self.maximumChunkBytes).contains(bytes.count),
              range.count == bytes.count, range.upperBound == total || bytes.count == Self.maximumChunkBytes else {
            throw GoogleDriveFailure.changed
        }
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.httpBody = bytes
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.setValue(String(bytes.count), forHTTPHeaderField: "Content-Length")
        request.setValue("bytes \(range.lowerBound)-\(range.upperBound - 1)/\(total)", forHTTPHeaderField: "Content-Range")
        return request
    }

    func requireAcknowledgement(_ reply: GoogleDriveHTTPTransport.Response, through end: Int,
                                total: Int, reservedID: String) throws {
        guard reply.location == nil else { throw GoogleDriveFailure.copyNeedsReview }
        let prefix = "bytes=0-\(end - 1)"
        if end < total {
            guard reply.status == 308, reply.body.isEmpty, reply.range == prefix else {
                throw GoogleDriveFailure.copyNeedsReview
            }
        } else {
            struct Created: Decodable { let id: String }
            guard [200, 201].contains(reply.status), reply.range == nil || reply.range == prefix,
                  let created = try? JSONDecoder().decode(Created.self, from: reply.body), created.id == reservedID else {
                throw GoogleDriveFailure.copyNeedsReview
            }
        }
    }
}
